"""Check immutable UART-service selection and independent upload boundaries.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_system_boot"""
import contextlib
from dataclasses import replace
import io
import json
import os
from pathlib import Path
from tests.soc_inputs import (
    copy_configs,
    copy_sources,
    fixture_board,
    fixture_path,
    fixture_tile,
    parked_soc,
    soc_config,
)
from tests.source_gate import require_socs
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from scripts import firmware, uart_upload
from scripts.build import layout, system, system_boot
from scripts.build.system import Clock, IO, Route, SoC, System, SystemLayout
from scripts.build.system_platform import Board, ClockSource, Pin, render_board

ROOT = Path(__file__).resolve().parents[1]
HAS_VERILATOR = bool(shutil.which(os.environ.get('VERILATOR', 'verilator')))
HAS_TOOLS = bool(HAS_VERILATOR and
                 shutil.which((os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')))


def fixture(root):
    copy_configs(root)
    for name in ('source', 'verification', 'testbench', 'scripts'):
        if name == "source":
            copy_sources(root)
        else:
            (root / name).symlink_to(ROOT / name, target_is_directory=True)
    spec = System(
        # Singlecycle and Hazard3 install different devices; the upload checks
        # here do not depend on the two SoCs sharing one map.
        comparative=False,
        socs=(SoC('left', str(fixture_path('cacheless', root=root)), 'cpu0', 'peripheral'),
              SoC('right', str(fixture_path('upstream', root=root)), 'cpu1', 'peripheral')),
        clocks=(Clock('cpu0'), Clock('cpu1'), Clock('peripheral')),
        io=(IO('rx0', 'input'), IO('tx0', 'output', clock='peripheral'),
            IO('rx1', 'input'), IO('tx1', 'output', clock='peripheral')),
        routes=(Route('rx0', 'left', 'uart_rx'), Route('tx0', 'left', 'uart_tx'),
                Route('rx1', 'right', 'uart_rx'), Route('tx1', 'right', 'uart_tx')))
    board = Board(fixture_board(), (ClockSource('cpu0', 25), ClockSource('cpu1', 20),
                                 ClockSource('peripheral', 100)),
                  (Pin('uart_rx', input='rx0'), Pin('uart_tx', output='tx0'),
                   Pin('ja', input='rx1', bit=0), Pin('ja', output='tx1', bit=1)))
    return spec, board


@unittest.skipUnless(HAS_TOOLS, 'RISC-V GCC or Verilator preprocessor unavailable')
class SelectedRuntimeTests(unittest.TestCase):
    """Check that the boot service and application share the selected runtime contract."""

    def test_direct_uart_wrapper_connects_restart_and_board_reset(self):
        _, spec, board, _ = system.load_system(fixture_path('board'))
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            selected = SystemLayout(spec, board=board, output=directory)
            wrapper = (selected.generated / 'mcu/wrapper.sv').read_text()
            self.assertIn(".RESTART_APPLICATION(1'b0)", wrapper)
            self.assertIn('.board_n_rst(board_n_rst)', wrapper)
            self.assertIn('.SEPARATE_BOARD_RESET(1)', wrapper)
            top = (selected.generated / 'prism_system.sv').read_text()
            self.assertIn(f'.board_n_rst({spec.socs[0].peripheral_clock}_n_rst)', top)
            command = [os.environ.get('VERILATOR', 'verilator'), '--lint-only', '--timing',
                       '-Wno-fatal', '--top-module', 'prism_system', *map(str, selected.sources)]
            result = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn('PINMISSING', result.stderr)

    def test_service_and_application_share_the_exported_workspace(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for stack in (2048, 4096):
                with self.subTest(stack=stack):
                    output = root / str(stack)
                    output.mkdir()
                    runtime = tomllib.loads((ROOT / 'boot/runtime.toml').read_text())
                    runtime['stack_bytes'] = stack
                    service = tomllib.loads((ROOT / 'boot/service.toml').read_text())
                    for data, keys in ((runtime, ('linker', 'sources', 'headers')),
                                       (service, ('startup', 'source', 'sources', 'headers', 'linker'))):
                        for key in keys:
                            value = data[key]
                            data[key] = ([str((ROOT / 'boot' / name).resolve()) for name in value]
                                         if isinstance(value, list) else str((ROOT / 'boot' / value).resolve()))
                    runtime_path = output / 'runtime.toml'
                    runtime_path.write_text(''.join(f'{key} = {json.dumps(value)}\n'
                                                   for key, value in runtime.items()))
                    service['runtime'] = str(runtime_path)
                    interfaces = service.pop('required_interfaces')
                    uart = service.pop('uart')
                    service_path = output / 'service.toml'
                    service_path.write_text(''.join(f'{key} = {json.dumps(value)}\n'
                                                   for key, value in service.items()) +
                                            '\n[required_interfaces]\n' +
                                            ''.join(f'{key} = {json.dumps(value)}\n'
                                                    for key, value in interfaces.items()) +
                                            '\n[uart]\n' + ''.join(f'{key} = {json.dumps(value)}\n'
                                                                  for key, value in uart.items()))
                    config = output / 'soc.toml'
                    config.write_text(f'extends = {json.dumps(str(fixture_path("scalar")))}\n'
                                      f'boot_service = {json.dumps(str(service_path))}\n')
                    spec = System(socs=(SoC('mcu', str(config), 'cpu', 'peripheral'),),
                                  clocks=(Clock('cpu'), Clock('peripheral')),
                                  io=(IO('rx', 'input'), IO('tx', 'output', clock='peripheral')),
                                  routes=(Route('rx', 'mcu', 'uart_rx'), Route('tx', 'mcu', 'uart_tx')))
                    board = Board(fixture_board(), (ClockSource('cpu', 25), ClockSource('peripheral', 100)),
                                  (Pin('uart_rx', input='rx'), Pin('uart_tx', output='tx')))
                    application = output / 'main.c'
                    application.write_text('int main(void) { return 0; }\n')
                    with contextlib.redirect_stdout(io.StringIO()):
                        selected = SystemLayout(spec, output=output / 'system', synthesis=True, board=board)
                        built = firmware.build('app', output / 'application', source=application,
                                               selected_layout=selected.layouts['mcu'])
                    target_path = Path(selected.boot_services['mcu']['software_target'])
                    target = system_boot.upload_target(target_path)
                    self.assertEqual(target['runtime']['stack_bytes'], stack)
                    self.assertEqual(built['stack_bytes'], stack)
                    self.assertIn(f'STACK_SIZE = {stack};', Path(target['artifacts']['runtime_linker']).read_text())
                    ram = target['memory_map']['storage']['ram']
                    self.assertTrue(uart_upload.load_image(Path(built['elf']), ram['base'], ram['bytes'] - stack))
                    target['runtime']['stack_bytes'] += 16
                    target_path.write_text(json.dumps(target))
                    with self.assertRaisesRegex(ValueError, 'map/runtime/clocks'):
                        system_boot.upload_target(target_path)


class SystemBootValidationTests(unittest.TestCase):
    """Reject unroutable or incompatible boot services before compiling any service."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.spec, self.board = fixture(self.root)
        require_socs(*(soc_config(soc.config, self.root) for soc in self.spec.socs))
        for module in (layout, system):
            root_patch = patch.object(module, 'ROOT', self.root)
            root_patch.start()
            self.addCleanup(root_patch.stop)

    def reject(self, spec, message, **options):
        with patch.object(system_boot, 'build') as compiler:
            with self.assertRaisesRegex(ValueError, message):
                SystemLayout(spec, output=self.root / 'output', board=options.pop('board', self.board), **options)
            compiler.assert_not_called()

    @unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
    def test_explicit_parked_system_does_not_compile_a_boot_service(self):
        parked = replace(self.spec, socs=tuple(replace(soc, config=parked_soc(soc.config, self.root, root=self.root))
                                               for soc in self.spec.socs))
        with patch.object(system_boot, 'build') as compiler:
            selected = SystemLayout(parked, output=self.root / 'parked')
            compiler.assert_not_called()
        self.assertEqual(selected.boot_services, {})

    def test_tile_without_loading_contract_is_rejected_before_build(self):
        from tests.tile_inputs import tile_soc
        component = self.root / 'unvalidated'
        shutil.copytree(fixture_tile('cacheless').parent, component)
        manifest = component / 'core.toml'
        text = manifest.read_text()
        self.assertEqual(text.count('validated_execution_contracts = ["prism_ram_upload_v1"]'), 1)
        text = text.replace('validated_execution_contracts = ["prism_ram_upload_v1"]', 'validated_execution_contracts = []')
        self.assertEqual(text.count('../../contracts/coherence.toml'), 1)
        text = text.replace('../../contracts/coherence.toml', str(ROOT / 'source/contracts/coherence.toml'))
        source = fixture_tile('cacheless', 'core')
        for reference in re.findall(r'"(\.\./[^"]+)"', text):
            text = text.replace(json.dumps(reference), json.dumps(str((source.parent / reference).resolve())))
        manifest.write_text(text)
        config = tile_soc(self.root / 'invalid_tile', manifest, soc='cacheless')
        bad = replace(self.spec.socs[1], config=str(config))
        self.reject(replace(self.spec, socs=(self.spec.socs[0], bad)), 'validated RAM code-loading execution contract')

    def test_uart_must_be_installed_at_reservation_base(self):
        original = (fixture_path('cacheless', root=self.root)).read_text()
        anchor = '[peripherals.uart]'
        self.assertEqual(original.count(anchor), 1)
        without_uart, removed = re.subn(r'\n\[peripherals\.uart\].*?(?=\n\[|\Z)', '', original, flags=re.S)
        self.assertEqual(removed, 1)
        for kind, text, message in (
                ('missing', without_uart, 'requires interface uart_registers'),
                # Offset 32 satisfies UART alignment within its 4-KiB slot,
                # while the boot service requires the reservation base.
                ('misplaced', original.replace(anchor, anchor + '\noffset = 32'),
                 'register bank with one-bit RX and TX at the .* reservation base')):
            with self.subTest(kind=kind):
                (self.root / f'configs/{kind}.toml').write_text(text)
                spec = replace(self.spec, socs=(replace(self.spec.socs[0], config=kind),), io=(), routes=())
                self.reject(spec, message, board=replace(self.board, pins=()))

    def test_boot_uart_rx_and_tx_require_logical_routes(self):
        for signal, pin in (('rx1', 'rx'), ('tx1', 'tx')):
            with self.subTest(pin=pin):
                spec = replace(self.spec, io=tuple(port for port in self.spec.io if port.name != signal),
                               routes=tuple(route for route in self.spec.routes if route.resource != signal))
                pins = tuple(p for p in self.board.pins if p.input != signal and p.output != signal)
                self.reject(spec, f'right: boot UART {pin} requires a logical I/O route',
                            board=replace(self.board, pins=pins))

    def test_invalid_or_missing_board_fails_before_compilation(self):
        self.reject(self.spec, 'require a board clock/routing declaration', board=None)
        self.reject(self.spec, 'Every system clock domain requires', board=replace(self.board, clocks=self.board.clocks[:-1]))
        self.reject(self.spec, 'overlapping physical output drivers',
                    board=replace(self.board, pins=(self.board.pins[0], Pin('ja', output='tx0', bit=1),
                                                    *self.board.pins[2:])))

    def test_application_rom_override_cannot_replace_immutable_service(self):
        image = self.root / 'replacement.hex'
        image.write_text('00000013\n') # nop
        self.reject(self.spec, 'ROM image override conflicts with the selected immutable boot service',
                    rom_images={'right': image})


@unittest.skipUnless(HAS_TOOLS, 'RISC-V GCC or Verilator preprocessor unavailable')
class SystemBootArtifactTests(unittest.TestCase):
    """Check clock/map provenance and immutable service exports using compiled ROMs."""
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.root = Path(directory.name)
        cls.spec, cls.board = fixture(cls.root)
        require_socs(*(soc_config(soc.config, cls.root) for soc in cls.spec.socs))
        for module in (layout, system):
            root_patch = patch.object(module, 'ROOT', cls.root)
            root_patch.start()
            cls.addClassCleanup(root_patch.stop)
        cls.output = cls.root / 'hardware'
        with contextlib.redirect_stdout(io.StringIO()):
            cls.selected = SystemLayout(cls.spec, output=cls.output, synthesis=True, board=cls.board)
        cls.rendered = render_board(cls.selected, cls.board)

    def target_path(self, name='left'):
        return Path(self.selected.boot_services[name]['software_target'])

    def copied_target(self):
        directory = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / 'target.json'
        path.write_bytes(self.target_path().read_bytes())
        return path

    def test_independent_exports_preserve_clock_constants_and_service_images(self):
        targets = [system_boot.upload_target(self.target_path(name)) for name in ('left', 'right')]
        self.assertEqual([t['loader']['clock_hz'] for t in targets], [25000000, 20000000])
        self.assertEqual([t['loader']['peripheral_hz'] for t in targets], [100000000, 100000000])
        self.assertEqual([t['uart']['rx']['resource'] for t in targets], ['uart_rx', 'ja'])
        self.assertTrue(all(not t['uart']['rx_shared_with'] for t in targets))
        self.assertNotEqual(targets[0]['loader']['directory'], targets[1]['loader']['directory'])
        for name, target in zip(('left', 'right'), targets):
            metadata = json.loads((Path(target['loader']['directory']) / 'build.json').read_text())
            self.assertIn(f"-DCLOCK_HZ={target['loader']['clock_hz']}u", metadata['command'])
            self.assertIn('-DUART_CLOCK_HZ=100000000u', metadata['command'])
            self.assertIn(f"-DRX_TIMEOUT_CYCLES={target['loader']['clock_hz']}u", metadata['command'])
            isolated = (self.selected.generated / name / 'isolated.sv').read_text()
            self.assertIn(self.selected.boot_services[name]['image'], isolated)
        manifest = json.loads((self.selected.generated / 'manifest.json').read_text())
        self.assertTrue(all(not soc['images'] and soc['boot_service'] for soc in manifest['socs']))

    def test_upload_rejects_bounds_and_overrides_before_opening_serial(self):
        target = system_boot.upload_target(self.target_path())
        capacity = target['memory_map']['storage']['ram']['bytes'] - target['runtime']['stack_bytes']
        image = self.root / 'oversized.bin'
        # b'\x13\0\0\0' is nop (0x00000013) in little-endian byte order.
        # The target fixes its service and runtime, so the uploader has no option to override them.
        cases = ((b'', (), 'Image must contain', 1),
                 (bytes(capacity + 1), (), 'preserving loader stack', 1),
                 (b'\x13\0\0\0', ('--baud', '9600'), 'does not match the boot service baud', 1),
                 (b'\x13\0\0\0', ('--runtime', 'arbitrary.toml'), 'unrecognized arguments: --runtime', 2))
        for data, extra, message, code in cases:
            with self.subTest(message=message):
                image.write_bytes(data)
                argv = ['uart_upload', '--port', '/dev/unopened-test-uart', '--target', str(self.target_path()),
                        '--image', str(image), *extra]
                stderr = io.StringIO()
                with patch('sys.argv', argv), patch.object(uart_upload, 'SerialPort') as serial, \
                     contextlib.redirect_stderr(stderr):
                    with self.assertRaises(SystemExit) as exited:
                        uart_upload.main()
                    self.assertEqual(exited.exception.code, code)
                    serial.assert_not_called()
                self.assertIn(message, stderr.getvalue())
        from tests.test_uart_upload import application
        base = target['memory_map']['storage']['ram']['base']
        image.write_bytes(application(capacity - 4, base, capacity=capacity))
        self.assertEqual(len(uart_upload.load_image(image, base, capacity)), capacity - 4)

    def test_shared_physical_rx_exports_refuse_independent_upload(self):
        # Distinct logical inputs can still be the same physical pad. The export
        # must identify that broadcast before any serial port is opened.
        board = replace(self.board, pins=(self.board.pins[0], self.board.pins[1],
                                          Pin('uart_rx', input='rx1'), self.board.pins[3]))
        with contextlib.redirect_stdout(io.StringIO()):
            selected = SystemLayout(self.spec, output=self.root / 'shared', board=board)
        for name, peer in (('left', 'right'), ('right', 'left')):
            path = Path(selected.boot_services[name]['software_target'])
            self.assertEqual(json.loads(path.read_text())['uart']['rx_shared_with'], [peer])
            with self.assertRaisesRegex(ValueError, 'RX is broadcast'):
                system_boot.upload_target(path)

    def test_service_artifact_and_export_tampering_are_detected(self):
        target_path = self.copied_target()
        original_target = json.loads(target_path.read_text())
        directory = Path(original_target['loader']['directory'])
        for filename in ('build.json', 'boot_rom.mem'):
            with self.subTest(artifact=filename):
                artifact = directory / filename
                original = artifact.read_bytes()
                try:
                    artifact.write_bytes(original + b'\n')
                    with self.assertRaisesRegex(ValueError, 'Immutable service artifacts changed'):
                        system_boot.upload_target(target_path)
                finally:
                    artifact.write_bytes(original)
        for field in ('clock_hz', 'peripheral_hz', 'baud'):
            with self.subTest(export=field):
                data = json.loads(json.dumps(original_target))
                data['loader'][field] += 1
                target_path.write_text(json.dumps(data))
                with self.assertRaisesRegex(ValueError, 'does not match its immutable service'):
                    system_boot.upload_target(target_path)
        data = json.loads(json.dumps(original_target))
        data['hart_count'] += 1
        target_path.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, 'hart_count'):
            system_boot.upload_target(target_path)
        data = json.loads(json.dumps(original_target))
        data['uart']['rx_shared_with'] = None
        target_path.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, 'rx_shared_with'):
            system_boot.upload_target(target_path)
        data = json.loads(json.dumps(original_target))
        data['runtime']['stack_bytes'] += 16
        target_path.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, 'does not match its immutable service'):
            system_boot.upload_target(target_path)
        original_target['runtime']['application_abi'] = 'prism_ram_app_v3'
        target_path.write_text(json.dumps(original_target))
        with self.assertRaisesRegex(ValueError, 'requires prism_ram_app_v4'):
            system_boot.upload_target(target_path)

    def test_application_changes_leave_generated_hardware_identical(self):
        # Application projects are operation inputs outside the hardware graph.
        # Regenerating the same hardware after editing a project must preserve
        # both RTL/constraints and the selected immutable loader artifacts.
        application = self.root / 'application.c'
        application.write_text('int main(void) { return 1; }\n')
        paths = [*self.selected.sources, self.selected.generated / 'manifest.json',
                 *(self.rendered[key] for key in ('source', 'xdc', 'tcl', 'manifest'))]
        paths += [Path(service['image']) for service in self.selected.boot_services.values()]
        before = {path: path.read_bytes() for path in paths}
        application.write_text('int main(void) { return 99; }\n')
        with contextlib.redirect_stdout(io.StringIO()):
            selected = SystemLayout(self.spec, output=self.output, synthesis=True, board=self.board)
        render_board(selected, self.board)
        self.assertEqual(before, {path: path.read_bytes() for path in paths})


if __name__ == '__main__':
    unittest.main()
