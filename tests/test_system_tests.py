"""Check system-test dispatch, fixture selection and generated public bindings.

Framework tests inspect generated source and build inputs; hardware assertions
execute in prism_system_tb and prism_system_fpga_tb through make sim.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_system_tests
"""
from dataclasses import replace
import io
from contextlib import redirect_stdout
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from types import SimpleNamespace
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from scripts import workflow
from scripts.build import system_tests
from scripts.build.layout import Layout
from scripts.build.system import SystemLayout, load_system
from tests.soc_inputs import fixture_bridge, fixture_path
from tests.source_gate import require_socs

ROOT = Path(__file__).resolve().parents[1]


class SystemTestRunnerTests(unittest.TestCase):
    """Verify dispatch of system cases and deduplication of bridge component runs."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-system-tests-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def test_board_bench_uses_configured_xvlog_for_glbl(self):
        xvlog = self.root / 'bin/custom-xvlog'
        xvlog.parent.mkdir()
        xvlog.touch(mode=0o755)
        with patch.dict(os.environ, {'PATH': '', 'XVLOG': str(xvlog)}, clear=True), \
                patch.object(system_tests, 'missing', return_value=[]):
            with self.assertRaisesRegex(RuntimeError, 'Missing Vivado glbl.v at ' + str(self.root)):
                system_tests.run_platform(self.root, [])

    def layouts(self, spec):
        return {soc.name: Layout(soc.config, build_root=self.root / soc.name) for soc in spec.socs}

    def one_soc_system(self):
        """The routed fixture reduced to its first SoC, shared input and private outputs."""
        manifest = self.root / 'one.toml'
        manifest.write_text(f'extends = {json.dumps(str(fixture_path("routed_pair")))}\n'
                            '[socs]\nsoc1 = false\nsoc2 = false\n'
                            '[nets]\noutput1 = false\nenable1 = false\noutput2 = false\nenable2 = false\n'
                            '[nets.shared_input]\nto = ["soc0.gpio_in"]\n[board.pins]\njb = false\njc = false\n')
        return manifest

    def test_sim_dispatches_the_system_suite(self):
        manifest = self.one_soc_system()
        self.assertIn('system', workflow.VERBS['sim'].kinds)
        with patch.object(workflow, 'system_output', return_value=self.root), \
                patch.object(system_tests, 'run') as runner, redirect_stdout(io.StringIO()):
            workflow.dispatch('sim', manifest, {})
        runner.assert_called_once()
        self.assertEqual(runner.call_args.args[:2], (manifest, self.root / 'sim/suite'))
        self.assertEqual(json.loads((self.root / 'sim/suite/run.json').read_text())['status'], 'passed')

    def test_system_case_selection_runs_only_the_matching_bench(self):
        manifest = self.one_soc_system()
        action = SimpleNamespace(record={})
        with patch.object(system_tests, 'run_cases') as run:
            system_tests.run_selection(manifest, self.root, action, {'CASE': 'composition'})
            run.assert_called_once()
            self.assertEqual(run.call_args.args[3], ['composition'])
            self.assertEqual(run.call_args.args[4], self.root / 'prism_system_tb')

    def test_system_suite_runs_its_cases_and_no_soc_suite(self):
        # run_soc reaches _run_soc whichever way a caller imports it.
        with patch.object(system_tests, 'missing', return_value=[]), \
                patch.object(system_tests, 'run_cases') as run, \
                patch('scripts.build.component_tests._run_soc') as soc, redirect_stdout(io.StringIO()):
            system_tests.run(self.one_soc_system(), self.root, SimpleNamespace(record={}))
        soc.assert_not_called()
        run.assert_called_once()
        self.assertEqual(run.call_args.args[3], ['composition'])
        self.assertEqual(run.call_args.kwargs, {'suite': True})

    def test_selected_soc_records_use_the_build_root_of_their_soc_manifest(self):
        manifest = self.one_soc_system()
        _, spec, _, _ = load_system(manifest)
        with patch.object(system_tests, 'missing', return_value=[]), \
                patch.object(system_tests.vendor, 'missing_for_socs', return_value=[]), \
                patch.object(system_tests, 'Layout', side_effect=lambda config, **options: (config, options)):
            _, _, layouts = system_tests.test_inputs(manifest, self.root, SimpleNamespace(record={}))
        # No build_root, so a selected record uses make sim <SoC manifest>'s models.
        self.assertEqual(layouts, {soc.name: (soc.config, {}) for soc in spec.socs})

    def test_system_runs_each_bridge_component_once(self):
        manifest = fixture_bridge()
        selected = SimpleNamespace(uart_bridges={'first': {'manifest': manifest}, 'second': {'manifest': manifest}})
        with patch('scripts.build.component_tests.run_component') as run:
            system_tests.run_system_components(selected, self.root, SimpleNamespace(record={}))
        self.assertEqual(run.call_count, 1)
        self.assertEqual(run.call_args.args[0], manifest)

    def test_a_nonstandard_map_without_fixture_regions_can_run_reset(self):
        for lookup, interface in ((system_tests.gpio_ports, 'prism_gpio_registers_v1'),
                                  (system_tests.uart_ports, 'prism_uart_registers_v1')):
            device = {'base': 32, 'data': {'interfaces': {'software': interface}}, 'connections': {}}
            layout = SimpleNamespace(peripherals=[device], memory={'mmio': {'regions': {'other': {'base': 32}}}})
            with self.subTest(interface=interface):
                self.assertIsNone(lookup(layout))

    def test_system_case_needs_a_complete_pass_marker(self):
        from scripts.build import artifacts
        _, spec, board, _ = load_system(self.one_soc_system())
        selected = SimpleNamespace(clocks=[clock.name for clock in spec.clocks], sources=[],
                                   upstream_files=[], verilator_flags=lambda: [])
        layouts = {'soc0': SimpleNamespace(core={}, memory={'ram_bytes': 64})}
        action = SimpleNamespace(record={'commands': []})

        def execute(command, log, **options):
            log.write_text(transcript)

        with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.root / 'store')), \
                patch.object(system_tests, 'SystemLayout', return_value=selected), \
                patch.object(system_tests, 'bindings', return_value=self.root / 'bindings.svh'), \
                patch.object(system_tests, 'application_images', return_value=[]), \
                patch.object(artifacts, 'compile_model'), patch.object(artifacts, 'execute', side_effect=execute), \
                redirect_stdout(io.StringIO()):
            for transcript in ('BYPASS=1 PASS_COUNT=0\n', 'PASS boot services: one host payload\n',
                               'PASS prism_system_tb CASE=uart\n', 'PASS prism_system_tb CASE=bridge_extra\n'):
                with self.subTest(transcript=transcript), self.assertRaisesRegex(RuntimeError, 'missing PASS'):
                    system_tests.run_cases(spec, layouts, board, ['bridge'], self.root / 'output', action)
            transcript = 'PASS boot services: one host payload\nPASS prism_system_tb CASE=bridge\n'
            system_tests.run_cases(spec, layouts, board, ['bridge'], self.root / 'output', action)
            self.assertEqual(action.record['cases'], ['bridge'])

    def test_platform_runner_accepts_named_trials_from_its_arguments(self):
        from scripts import run_board_bench
        trials = [('first', self.root / 'trial1.toml'), ('second', self.root / 'trial2.toml')]
        arguments = [word for name, path in trials for word in ('--trial', name, str(path))]
        output = self.root / 'results'
        with patch.object(sys, 'argv', [str(run_board_bench.__file__), *arguments, '--output', str(output)]), \
                patch.object(run_board_bench, 'run_platform') as run:
            run_board_bench.main()
        destination, received = run.call_args.args
        self.assertEqual(destination, output)
        self.assertEqual(list(received), trials)

    def test_composition_case_needs_shared_input_and_private_outputs(self):
        _, spec, board, _ = load_system(self.one_soc_system())
        layouts = self.layouts(spec)
        self.assertEqual(system_tests.cases(spec, layouts, board), ['composition'])
        missing_enable = replace(spec, routes=tuple(route for route in spec.routes if route.port != 'gpio_oe'))
        self.assertEqual(system_tests.cases(missing_enable, layouts, board), ['reset'])
        layouts['soc0'].boot_service = Path('a-loader')
        self.assertEqual(system_tests.cases(spec, layouts, board), ['reset'])

    def test_uart_case_requires_independent_routes(self):
        _, spec, board, _ = load_system(fixture_path("serial_pair"))
        # Keep this selection test independent of optional upstream CPU sources.
        spec = replace(spec, socs=(spec.socs[0], replace(spec.socs[1], config=spec.socs[0].config)))
        layouts = self.layouts(spec)
        self.assertEqual(system_tests.cases(spec, layouts, board), ['uart'])
        source = next(route.resource for route in spec.routes if route.soc == 'control' and route.port == 'uart_rx')
        shared = replace(spec, routes=tuple(replace(route, resource=source)
                         if route.soc == 'experiment' and route.port == 'uart_rx' else route for route in spec.routes))
        self.assertEqual(system_tests.cases(shared, layouts, board), ['reset'])
        uart = next(device for device in layouts['control'].peripherals if device['name'] == 'uart')
        uart['base'] += 32
        self.assertEqual(system_tests.cases(spec, layouts, board), ['reset'])
        uart['base'] -= 32
        slower = replace(board, clocks=tuple(replace(clock, mhz=50) if clock.domain == 'peripheral' else clock
                                             for clock in board.clocks))
        self.assertEqual(system_tests.cases(spec, layouts, slower), ['reset'])

    def test_bridge_case_uses_the_manifest_target_order(self):
        _, spec, board, _ = load_system(fixture_path("bridged_pair"))
        spec = replace(spec, socs=(spec.socs[0], replace(spec.socs[1], config=spec.socs[0].config)))
        layouts = self.layouts(spec)
        self.assertEqual(system_tests.cases(spec, layouts, board), ['bridge'])
        reversed_bridge = replace(spec.uart_bridges[0], targets=('experiment', 'control'))
        self.assertEqual(system_tests.cases(replace(spec, uart_bridges=(reversed_bridge,)), layouts, board), ['bridge'])
        selected = SimpleNamespace(clocks={clock.name: clock for clock in spec.clocks},
            instances={soc.name: soc for soc in spec.socs}, layouts=layouts,
            connections={}, uart_bridges={'serial': {'spec': reversed_bridge}},
            io={resource.name: resource for resource in spec.io})
        text = system_tests.bindings(selected, self.root / 'bridge.svh', 'bridge').read_text()
        self.assertIn('.experiment_dbg_data(debug_data[0])', text)
        self.assertIn('.control_dbg_data(debug_data[1])', text)

        layouts['control'].software_target['compiler']['march'] = 'rv32i'
        self.assertEqual(system_tests.cases(spec, layouts, board), ['reset'])
        self.assertEqual(system_tests.cases(replace(spec, uart_bridges=(reversed_bridge,)), layouts, board), ['bridge'])

    def test_broadcast_checks_each_boot_rom_in_bridge_target_order(self):
        words = {'first': 0x12345678, 'second': 0x90abcdef}
        services = {}
        layouts = {}
        for name, word in words.items():
            directory = self.root / name
            directory.mkdir()
            (directory / 'program.bin').write_bytes(bytes(4) + word.to_bytes(4, 'little'))
            services[name] = {'metadata': directory / 'build.json'}
            layouts[name] = object()
        bridge = SimpleNamespace(targets=('second', 'first'))
        selected = SimpleNamespace(uart_bridges={'link': {'spec': bridge}},
                                   boot_services=services, layouts=layouts)

        def build(kind, output, source, *, defines, selected_layout):
            self.assertIs(selected_layout, layouts[bridge.targets[0]])
            output.mkdir()
            (output / 'program.bin').write_bytes(bytes(32))

        with patch('scripts.firmware.build', side_effect=build):
            args = system_tests.application_images(selected, self.root, 'bridge')
        for index, name in enumerate(bridge.targets):
            self.assertIn(f'+ROM_WORD{index}={words[name]:08x}', args)

    def test_bridge_broadcast_needs_one_uart_address_for_the_shared_image(self):
        _, spec, board, _ = load_system(fixture_path("bridged_pair"))
        spec = replace(spec, socs=(spec.socs[0], replace(spec.socs[1], config=spec.socs[0].config)))
        layouts = self.layouts(spec)
        target = spec.uart_bridges[0].targets[1]
        other = layouts[target]
        region = other.memory['mmio']['regions']['uart']
        memory = self.root / 'map.toml'
        memory.write_text(f'extends = "{other.memory_path}"\n[mmio.regions.uart]\n'
                          f'base = {region["base"] + region["bytes"]}\n')
        config = self.root / 'relocated.toml'
        config.write_text(f'extends = "{other.config_path}"\nmemory = "{memory}"\n')
        layouts[target] = Layout(config, build_root=self.root / 'relocated')
        self.assertTrue(system_tests.uart_ports(layouts[target]))
        self.assertEqual(system_tests.cases(spec, layouts, board), ['reset'])

    def test_bridge_broadcast_needs_one_hart_count_for_the_shared_image(self):
        _, spec, board, _ = load_system(fixture_path("bridged_pair"))
        second = replace(spec.socs[1], config=fixture_path("coherent_pair"))
        spec = replace(spec, socs=(spec.socs[0], second))
        layouts = self.layouts(spec)
        self.assertEqual([layout.software_target['hart_count'] for layout in layouts.values()], [1, 2])
        self.assertEqual(system_tests.cases(spec, layouts, board), ['reset'])

    def test_bridge_broadcast_uses_each_boot_services_stack_size(self):
        _, spec, board, _ = load_system(fixture_path("bridged_pair"))
        shutil.copytree(ROOT / 'boot', self.root / 'boot')
        (self.root / 'firmware').symlink_to(ROOT / 'firmware', target_is_directory=True)
        runtime = self.root / 'boot/runtime.toml'
        profile = runtime.read_text()
        size = tomllib.loads(profile)['stack_bytes']
        anchor = f'stack_bytes = {size}'
        self.assertEqual(profile.count(anchor), 1)
        runtime.write_text(profile.replace(anchor, f'stack_bytes = {2 * size}'))
        config = self.root / 'larger-stack.toml'
        config.write_text(f'extends = "{spec.socs[0].config}"\nboot_service = "boot/service.toml"\n')
        spec = replace(spec, socs=(spec.socs[0], replace(spec.socs[1], config=config)))
        layouts = self.layouts(spec)
        self.assertEqual(system_tests.cases(spec, layouts, board), ['reset'])

    def test_bindings_contain_only_the_manifest_port_connections(self):
        _, spec, _, _ = load_system(self.one_soc_system())
        layouts = self.layouts(spec)
        selected = SimpleNamespace(clocks={clock.name: clock for clock in spec.clocks},
            instances={soc.name: soc for soc in spec.socs}, layouts=layouts,
            connections={(route.soc, route.port): route.resource for route in spec.routes},
            uart_bridges={}, io={resource.name: resource for resource in spec.io})
        path = system_tests.bindings(selected, self.root / 'bindings.svh')
        text = path.read_text()
        self.assertIn('.fast_clk(clocks[0])', text)
        self.assertIn(".soc0_dbg_addr(14'(debug_address))", text)
        self.assertIn(".soc0_dbg_write(1'b0)", text)
        self.assertIn('.soc0_dbg_data(debug_data[0])', text)
        self.assertIn('.shared_input(shared_input)', text)
        self.assertIn('.output0(outputs[0])', text)
        self.assertIn('.enable0(enables[0])', text)
        self.assertNotRegex(text, r'\b(initial|always|assert|task|module)\b|\$fatal')

    def test_composition_images_derive_addresses_from_each_layout(self):
        _, spec, _, _ = load_system(self.one_soc_system())
        layouts = self.layouts(spec)
        with patch('scripts.build_image.build') as build:
            roms, rams = system_tests.composition_images(spec, layouts, self.root)
        self.assertEqual(set(roms), {'soc0'})
        self.assertEqual(build.call_args.kwargs['selected_layout'], layouts['soc0'])
        self.assertEqual(build.call_args.args[3], ['ADDEND=3', 'ENABLE=129'])
        self.assertEqual(rams['soc0'].read_text().splitlines()[0], '00000011')
        self.assertEqual(len(rams['soc0'].read_text().splitlines()), layouts['soc0'].memory['ram_bytes'] // 4)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_reference_system_elaborates_one_private_namespace_per_soc(self):
        _, spec, _, _ = load_system(fixture_path("routed_pair"))
        require_socs(*(soc.config for soc in spec.socs))
        selected = SystemLayout(spec, output=self.root)
        xml = self.root / 'design.xml'
        waivers = sorted({warning for layout in selected.layouts.values()
                          for warning in layout.core.get('lint_waivers', [])})
        result = subprocess.run([os.environ.get('VERILATOR', 'verilator'), '--xml-only', '--timing',
                                 '--timescale-override', '1ns/1ps', '-Wno-WIDTH',
                                 *['-Wno-' + warning for warning in waivers],
                                 '--top-module', 'prism_system',
                                 '--xml-output', str(xml), *selected.verilator_flags(),
                                 *map(str, selected.sources)],
                                text=True, capture_output=True, cwd=ROOT)
        self.assertEqual(result.returncode, 0, result.stderr)
        cells = [cell.attrib.get('submodname', '') for cell in ET.parse(xml).iter('cell')]
        self.assertEqual(sum(name.startswith('prism_instance_') for name in cells), len(spec.socs))
        peripherals = {tomllib.loads(path.read_text())['entrypoints']['peripheral']['top']
                       for path in (ROOT / 'source/soc/peripherals').glob('*/component.toml')}
        for soc in spec.socs:
            self.assertEqual(cells.count(f'prism_instance_{soc.name}'), 1)
            layout = selected.layouts[soc.name]
            modules = [layout.assembly['entrypoints']['soc']['top'], layout.tile_entry['top']]
            modules.extend(layout.components.entry(manifest, entry)['top']
                           for manifest, entry, _ in layout.soc_components.values())
            installed = {device['data']['entrypoints']['peripheral']['top'] for device in layout.peripherals}
            for module in [*modules, *installed]:
                prefix = f'soc_{soc.name}_{module}'
                self.assertEqual(sum(name == prefix or name.startswith(prefix + '__') for name in cells),
                                 1, (prefix, cells))
            for module in peripherals - installed:
                prefix = f'soc_{soc.name}_{module}'
                self.assertFalse(any(name == prefix or name.startswith(prefix + '__') for name in cells), prefix)


if __name__ == '__main__':
    unittest.main()
