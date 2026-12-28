"""Validate buffered-transport ownership before preprocessing or service builds.

The tests load verification/configs/system_uart_bridge.toml with its Hazard3
experiment SoC replaced by configs/base.toml, so they need no upstream source;
an optional test composes the unmodified fixture when the pinned Hazard3 source
is installed.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_system_uart_bridge"""
from dataclasses import replace
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from tests.soc_inputs import fixture_path, parked_soc

from scripts.build import manifests, system_boot
from scripts.build.components import Components
from scripts.build.memory_primitives import supplied
from scripts.build.system import IO, Route, SystemLayout, UARTBridge, load_system
from scripts.build.system_platform import Pin, render_board

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = fixture_path('bridged_pair')
HAS_VERILATOR = shutil.which(os.environ.get('VERILATOR', 'verilator')) is not None
HAS_GCC = shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc') is not None


@unittest.skipUnless(HAS_VERILATOR, 'Verilator unavailable')
class SystemUARTBridgeTests(unittest.TestCase):
    """Validate bridge membership, physical endpoints and retained-reset generation."""

    def setUp(self):
        _, spec, self.board, _ = load_system(FIXTURE)
        self.assertEqual([soc.name for soc in spec.socs], ['control', 'experiment'])
        experiment = replace(spec.socs[1], config=str(fixture_path('scalar')))
        self.spec = replace(spec, socs=(spec.socs[0], experiment))
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.output = Path(temporary.name)

    def reject(self, specification, message, **options):
        with patch.object(system_boot, 'build') as compiler:
            with self.assertRaisesRegex(ValueError, message):
                SystemLayout(specification, output=self.output, board=options.pop('board', self.board), **options)
            compiler.assert_not_called()

    def test_invalid_membership_and_clock_are_rejected_before_compilation(self):
        original = self.spec.uart_bridges[0]
        for bridge, message in (
                (replace(original, targets=()), '1..32 unique'),
                (replace(original, targets=('control', 'control')), '1..32 unique'),
                (replace(original, targets=('missing',)), 'unknown or multiply')):
            with self.subTest(bridge=bridge):
                self.reject(replace(self.spec, uart_bridges=(bridge,)), message)
        self.reject(replace(self.spec, uart_bridges=(original, replace(original, name='second'))), 'already owned')
        # The bridge clock is the members' shared peripheral domain.
        soc = replace(self.spec.socs[0], peripheral_clock='control_cpu')
        self.reject(replace(self.spec, socs=(soc, self.spec.socs[1])), 'share one peripheral clock')
        transmit = IO('serial_tx', 'output', clock='control_cpu')
        self.reject(replace(self.spec, io=(self.spec.io[0], transmit)), 'IO clock mismatch')

    def test_bridge_protocol_fields_require_integers_before_building_the_loader(self):
        bridge = self.spec.uart_bridges[0]
        component = Path(bridge.component)
        protocol = tomllib.loads(component.read_text())['protocol']
        variant = self.output / 'bridge.toml'
        spec = replace(self.spec, uart_bridges=(replace(bridge, component=str(variant)),))
        variants = [(key, float(number)) for key, number in protocol.items()]
        for field, value in [*variants, ('version', True)]:
            with self.subTest(field=field, value=value):
                variant.write_text(f'extends = {json.dumps(str(component))}\n[protocol]\n'
                                   f'{field} = {json.dumps(value)}\n')
                self.reject(spec, rf'protocol\.{field} must be an integer')

    def test_io_and_name_ownership_are_checked(self):
        bridge = self.spec.uart_bridges[0]
        for candidate, message in (
                (replace(bridge, name='bad-name'), 'unique RTL identifiers'),
                (replace(bridge, rx='missing'), 'one-bit logical IO'),
                (replace(bridge, rx='serial_tx'), 'one-bit logical IO'),
                (replace(bridge, tx='serial_rx'), 'one-bit logical IO')):
            with self.subTest(bridge=candidate):
                self.reject(replace(self.spec, uart_bridges=(candidate,)), message)
        spec = replace(self.spec, io=(IO('serial_rx', 'input', 2), self.spec.io[1]))
        self.reject(spec, 'one-bit logical IO')
        spec = replace(self.spec, io=(*self.spec.io, IO('serial_reset', 'input')))
        self.reject(spec, 'collide')
        spec = replace(self.spec, routes=(Route('serial_rx', 'control', 'uart_rx'),))
        self.reject(spec, 'conflicts with direct routing')
        # A bridge named experiment_mem generates experiment_mem_valid, an external RAM port.
        storage = replace(self.spec.socs[1], config=str(fixture_path('soc', section='external_storage')))
        spec = replace(self.spec, socs=(self.spec.socs[0], storage),
                       uart_bridges=(replace(bridge, name=f'{storage.name}_mem'),))
        self.reject(spec, 'UART bridge names collide')

    def test_service_execution_and_board_boundaries(self):
        soc = replace(self.spec.socs[0], config=parked_soc('cacheless', self.output))
        self.reject(replace(self.spec, socs=(soc, self.spec.socs[1])), 'need a boot service')
        self.reject(self.spec, 'board clock/routing declaration', board=None)
        domain = self.spec.socs[0].peripheral_clock
        clocks = tuple(replace(clock, mhz=50) if clock.domain == domain else clock for clock in self.board.clocks)
        self.reject(self.spec, 'requires a peripheral clock of', board=replace(self.board, clocks=clocks))
        self.reject(self.spec, 'Every declared system IO', board=replace(self.board, pins=self.board.pins[:1]))
        image = self.output / 'replacement.mem'
        image.write_text('00000013\n') # nop
        self.reject(self.spec, 'ROM image override conflicts', rom_images={'control': image})

    @unittest.skipUnless(HAS_GCC, 'RISC-V GCC unavailable')
    def test_selected_bridge_entrypoint_can_use_a_different_top(self):
        bridge = self.spec.uart_bridges[0]
        component = Path(bridge.component)
        data = tomllib.loads(component.read_text())
        entry = data['entrypoints']['bridge']
        sources = []
        anchor = f"module {entry['top']} #("
        matches = 0
        for filename in entry['files']:
            path = self.output / Path(filename).name
            source = (component.parent / filename).read_text()
            matches += source.count(anchor)
            path.write_text(source.replace(anchor, 'module fixture_bridge #('))
            sources.append(str(path))
        self.assertEqual(matches, 1)
        variant = self.output / 'bridge.toml'
        variant.write_text(f'extends = {json.dumps(str(component))}\nfiles = {json.dumps(sources)}\n'
                           '[entrypoints.bridge]\ntop = "fixture_bridge"\n'
                           f'files = {json.dumps(sources)}\n')
        spec = replace(self.spec, uart_bridges=(replace(bridge, component=str(variant)),))
        with contextlib.redirect_stdout(io.StringIO()):
            selected = SystemLayout(spec, output=self.output, board=self.board, synthesis=True)
        self.assertIn(f'fixture_bridge #(.TARGETS({len(bridge.targets)})) {bridge.name}_bridge',
                      (selected.generated / 'prism_system.sv').read_text())

    @unittest.skipUnless(HAS_GCC, 'RISC-V GCC unavailable')
    def test_two_bridges_reuse_component_and_reject_ambiguous_physical_rx(self):
        component = self.spec.uart_bridges[0].component
        specification = replace(self.spec,
            io=(IO('rx0', 'input'), IO('tx0', 'output', clock='peripheral'),
                IO('rx1', 'input'), IO('tx1', 'output', clock='peripheral')),
            uart_bridges=(UARTBridge('serial0', 'rx0', 'tx0', ('control',), component),
                          UARTBridge('serial1', 'rx1', 'tx1', ('experiment',), component)))
        board = replace(self.board, pins=(Pin('uart_rx', input='rx0'), Pin('uart_tx', output='tx0'),
                                        Pin('ja', input='rx1', bit=0), Pin('ja', output='tx1', bit=1)))
        ambiguous = replace(board, pins=(*board.pins[:2], Pin('uart_rx', input='rx1'), board.pins[3]))
        self.reject(specification, 'Physical boot UART RX', board=ambiguous)
        with contextlib.redirect_stdout(io.StringIO()):
            selected = SystemLayout(specification, output=self.output, board=board, synthesis=True)
        components = Components()
        components.load(component)
        compiled = selected.architecture.sources(components.sources(component, 'bridge'), supplied(components))
        for source in compiled:
            self.assertEqual(selected.sources.count(source), 1)
        self.assertEqual(set(selected.uart_bridges), {'serial0', 'serial1'})
        for name in selected.uart_bridges:
            self.assertEqual(len(json.loads((selected.generated / name / 'bridge-target.json').read_text())['targets']), 1)

    @unittest.skipUnless(HAS_GCC, 'RISC-V GCC unavailable')
    def test_generated_single_connector_group_and_retained_reset(self):
        with contextlib.redirect_stdout(io.StringIO()):
            selected = SystemLayout(self.spec, output=self.output, board=self.board, synthesis=True)
        exported = json.loads((selected.generated / 'serial/bridge-target.json').read_text())
        self.assertEqual(list(exported['targets']), ['control', 'experiment'])
        self.assertEqual(exported['schema'], 'prism_uart_bridge_target_v1')
        for index, name in enumerate(exported['targets']):
            target = system_boot.upload_target(exported['targets'][name])
            service = manifests.load(selected.layouts[name].boot_service, manifests.SERVICE)
            self.assertEqual(target['loader']['transport'], service['transport'])
            self.assertEqual(target['uart']['bridge']['index'], index)
            self.assertEqual(target['uart']['rx_shared_with'], [])
            bridge = self.spec.uart_bridges[0]
            self.assertEqual(target['uart']['rx']['resource'], next(p.resource for p in self.board.pins if p.input == bridge.rx))
            self.assertEqual(target['uart']['tx']['resource'], next(p.resource for p in self.board.pins if p.output == bridge.tx))
        top = (selected.generated / 'prism_system.sv').read_text()
        self.assertIn('input wire serial_cold_n_rst', top)
        self.assertIn('control_cpu_release_allow = control_cpu_n_rst && !serial_reset[0]', top)
        rendered = render_board(selected, self.board)
        board = rendered['source'].read_text()
        self.assertIn('logic [2:0] serial_cold_release = 0', board)
        self.assertIn('.serial_cold_n_rst(serial_cold_release[2])', board)
        self.assertNotIn('PMOD_JA', board)
        # Application edits are outside the hardware graph and cannot change it.
        paths = [*selected.sources, rendered['source'], rendered['xdc'],
                 *(Path(v['image']) for v in selected.boot_services.values())]
        before = {p: p.read_bytes() for p in paths}
        (self.output / 'application.c').write_text('int main(void){return 9;}\n')
        with contextlib.redirect_stdout(io.StringIO()):
            repeated = SystemLayout(self.spec, output=self.output, board=self.board, synthesis=True)
            render_board(repeated, self.board)
        self.assertEqual(before, {p: p.read_bytes() for p in paths})

    @unittest.skipUnless(HAS_GCC, 'RISC-V GCC unavailable')
    def test_tile_clock_gets_its_own_gated_reset_release(self):
        # The experiment tile runs on the control SoC's CPU domain.
        experiment = replace(self.spec.socs[1], tile_clocks=('control_cpu',))
        spec = replace(self.spec, socs=(self.spec.socs[0], experiment))
        with contextlib.redirect_stdout(io.StringIO()):
            selected = SystemLayout(spec, output=self.output, board=self.board, synthesis=True)
        top = (selected.generated / 'prism_system.sv').read_text()
        self.assertIn('wire experiment_tile_control_cpu_release_allow = control_cpu_n_rst && !serial_reset[1]', top)
        self.assertIn('.tile_n_rst({experiment_tile_control_cpu_release[2]})', top)
        self.assertNotIn('control_tile_', top)
        # The boot service runs on hart 0, so it is built for the tile clock.
        target = json.loads((selected.generated / 'experiment/software-target.json').read_text())
        self.assertEqual(target['loader']['clock_hz'], 25000000)

if __name__ == '__main__':
    unittest.main()
