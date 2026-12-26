"""Application ELF validation, ROM/UART simulation and result invalidation.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_sim_app"""
from contextlib import redirect_stdout
import io
import json
import os
import re
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import sim_app, workflow
from scripts.build import manifests
from tests.soc_inputs import fixture_path
from scripts.build.layout import Layout
from tests.test_uart_upload import application, elf

ROOT = Path(__file__).resolve().parents[1]
HAS_TOOLS = bool(shutil.which(os.environ.get('VERILATOR', 'verilator')) and
                 shutil.which((os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')))


class ApplicationValidationTests(unittest.TestCase):
    """Reject invalid application inputs before invoking a compiler or simulator."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name)
        environment = patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.output / 'store'))
        environment.start()
        self.addCleanup(environment.stop)
        self.layout = Layout(fixture_path('scalar'), build_root=self.output / 'hardware')
        self.app = self.output / 'app.elf'
        self.address = self.layout.memory['ram_base']
        self.capacity = self.layout.memory['ram_bytes'] - self.layout.software_target['runtime']['stack_bytes']

    def image(self, **overrides):
        return elf(**{'address': self.address, 'capacity': self.capacity, **overrides})

    def test_upload_image_is_used_without_bss_or_elf_headers(self):
        self.app.write_bytes(self.image())
        ram = sim_app.prepare(self.layout, self.app, self.output)
        words = [int(line, 16) for line in ram.read_text().splitlines()]
        image = b''.join(struct.pack('<I', word) for word in words)
        self.assertEqual(image[:64], application(address=self.address, capacity=self.capacity))
        self.assertEqual(image[64:], bytes(self.layout.memory['ram_bytes'] - 64))
        bindings = (self.output / 'app_soc_instance.vh').read_text()
        self.assertIn('.RESTART_APPLICATION(restart_application)', bindings)
        self.assertIn('.uart_tx(uart_tx)', bindings)
        self.assertIn('.uart_rx(uart_rx)', bindings)
        self.assertIn('.spi_miso(1\'d0)', bindings)

    def test_loopbacks_and_expected_outputs_validate_selected_port_contracts(self):
        self.app.write_bytes(self.image())
        sim_app.prepare(self.layout, self.app, self.output,
                        loopbacks={'gpio_in': ('gpio_out', 'gpio_oe'), 'spi_miso': ('spi_mosi',)},
                        pin_expectations={'gpio_out': 0x80})
        bindings = (self.output / 'app_soc_instance.vh').read_text()
        self.assertIn('.gpio_in(pin_gpio_out & pin_gpio_oe)', bindings)
        self.assertIn('.spi_miso(pin_spi_mosi)', bindings)
        self.assertIn("assign application_gpio_out = pin_gpio_out;", bindings)
        self.assertNotIn("application_outputs_match", bindings)
        parameters = sim_app.output_parameters(self.layout.assembly['peripheral_ports'],
                                               {'gpio_out': 0x80, 'spi_sck': 1})
        self.assertGreater(parameters['APP_OUTPUT_BITS'], 8)
        self.assertNotEqual(parameters['APP_OUTPUT_MASK'], f"{parameters['APP_OUTPUT_BITS']}'h0")
        self.assertIn('assign application_outputs = {', bindings)
        for options, message in (
                ({'loopbacks': {'missing': ('gpio_out',)}}, 'non-UART input'),
                ({'loopbacks': {'uart_rx': ('spi_mosi',)}}, 'non-UART input'),
                ({'loopbacks': {'gpio_in': ()}}, 'output names'),
                ({'loopbacks': {'gpio_in': ('spi_mosi',)}}, 'matching widths'),
                ({'loopbacks': {'gpio_in': ('gpio_in',)}}, 'matching widths'),
                ({'pin_expectations': {'gpio_in': 0}}, 'requires an output'),
                ({'pin_expectations': {'gpio_out': 256}}, 'fit the output width'),
                ({'pin_expectations': {'gpio_out': -1}}, 'fit the output width')):
            with self.subTest(options=options), self.assertRaisesRegex(ValueError, message):
                sim_app.prepare(self.layout, self.app, self.output, **options)

    def test_uart_rx_options_fail_before_compilation(self):
        for options in ({'rx_trigger': ''}, {'rx_trigger': 1}, {'rx_byte': -1}, {'rx_byte': 256}):
            with self.subTest(options=options), patch.object(sim_app, 'build') as compiler:
                with self.assertRaisesRegex(ValueError, 'RX'):
                    sim_app.simulate(self.layout, self.app, self.output, **options)
                compiler.assert_not_called()

    def test_invalid_images_and_limits_fail_before_compiler(self):
        for data, message in ((b'binary', 'requires.*ELF'),
                              (self.image(address=self.address + self.layout.memory['ram_bytes']),
                               f'incompatible with SoC {self.layout.name}'),
                              (self.image(memsize=self.capacity + 1), 'outside application RAM'),
                              (self.image(payload=bytes(64)), 'header')):
            self.app.write_bytes(data)
            with self.subTest(message=message), patch.object(sim_app, 'build') as compiler:
                with self.assertRaisesRegex(ValueError, message):
                    sim_app.simulate(self.layout, self.app, self.output)
                compiler.assert_not_called()
        with patch.object(sim_app, 'build') as compiler:
            with self.assertRaisesRegex(ValueError, 'timeout-ms'):
                sim_app.simulate(self.layout, self.app, self.output, timeout_ms=0)
            compiler.assert_not_called()

    def test_selected_map_and_restart_contract_are_required(self):
        self.app.write_bytes(self.image())
        with patch.dict(self.layout.memory, ram_base=0xa0000000):
            with self.assertRaisesRegex(ValueError, '0xa0000000'):
                sim_app.prepare(self.layout, self.app, self.output)
        with patch.dict(self.layout.assembly['interfaces'], application_restart='unsupported'):
            with self.assertRaisesRegex(ValueError, 'rom_restart_v2'):
                sim_app.prepare(self.layout, self.app, self.output)

    def test_workflow_forwards_application_variables_at_the_soc_target_clock(self):
        self.app.write_bytes(self.image())
        verb, manifest, values = workflow.parse(
            ['sim', str(fixture_path('scalar')), f'APP={self.app}', 'EXPECT=Hello world',
             'TIMEOUT_MS=42', 'PROFILE=1', 'PROFILE_TRACE=25', f'OUTPUT={self.output / "run"}'], {})
        with patch.object(sim_app, 'simulate', return_value={'result': 'passed'}) as run, \
                redirect_stdout(io.StringIO()):
            workflow.dispatch(verb, manifest, values)
        self.assertEqual(run.call_args.kwargs['expect'], 'Hello world')
        self.assertEqual(run.call_args.kwargs['timeout_ms'], 42)
        self.assertTrue(run.call_args.kwargs['profile'])
        self.assertEqual(run.call_args.kwargs['profile_trace'], 25)
        self.assertEqual(run.call_args.args[0].target_clock_mhz, self.layout.config['target_clock_mhz'])
        record = json.loads((self.output / 'run/run.json').read_text())
        self.assertEqual(record['application_simulation'], {'result': 'passed'})
        for setting in ('PROGRAM=benchmarks/binary_search.c', 'ARGS=--clock-hz 20000000'):
            with self.subTest(setting=setting), self.assertRaisesRegex(ValueError, setting.split('=')[0]):
                workflow.parse(['sim', str(fixture_path('scalar')), f'APP={self.app}', setting], {})

    def test_loader_runs_at_the_soc_target_clock(self):
        self.app.write_bytes(self.image())
        with patch.object(sim_app, 'build', side_effect=RuntimeError('stop after loader request')) as loader:
            with self.assertRaisesRegex(RuntimeError, 'stop after loader'):
                sim_app.simulate(self.layout, self.app, self.output)
        hz = int(self.layout.config['target_clock_mhz'] * 1_000_000)
        self.assertEqual((loader.call_args.kwargs['clock_hz'], loader.call_args.kwargs['peripheral_hz']), (hz, hz))


@unittest.skipUnless(HAS_TOOLS, 'RISC-V GCC or Verilator unavailable')
class ApplicationSimulationTests(unittest.TestCase):
    """Exercise ROM initialization and application completion through the production SoC."""

    def test_real_rom_restart_uart_timeout_and_masked_wfi(self):
        # One independent Make application and model cover both completion modes
        # and timeout, including BSS clearing and an initialized RAM value.
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            project = output / 'project'
            project.mkdir()
            (project / 'Makefile').write_bytes((ROOT / 'examples/standalone/Makefile').read_bytes())
            source = (ROOT / 'examples/standalone/main.c').read_text()

            def insert_before(text, anchor, addition):
                # Each edit must find its anchor in the example; a silent miss
                # would build a different program than the one this test checks.
                self.assertIn(anchor, text, f'examples/standalone/main.c lost anchor {anchor!r}')
                return text.replace(anchor, addition + anchor, 1)

            source = insert_before(source, 'int main(void)', 'volatile unsigned bss;\nvolatile unsigned data = 123;\n')
            source = insert_before(source, '    const char *message', '    if (bss || data != 123) for (;;) {}\n')
            # Mask interrupts and execute WFI before the example's final idle loop.
            final_loop = re.search(r'\n    for \(;;\) \{\s*\}\n\}\s*$', source)
            self.assertIsNotNone(final_loop, 'examples/standalone/main.c no longer ends in an idle loop')
            source = (source[:final_loop.start()] + '\n    __asm__ volatile ("csrwi mie, 0; wfi");'
                      + source[final_loop.start():])
            (project / 'main.c').write_text(source)
            gcc = (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')
            subprocess.run(['make', '-C', str(project), f'PRISM_ROOT={ROOT}',
                            'CROSS_COMPILE=' + gcc.removesuffix('gcc')], check=True, capture_output=True)
            simulation = output / 'simulation'
            # One device limits the peripheral clock, so the UART's reset divider
            # gives a wrong baud rate: the application relies on the rate it
            # finds, as an uploaded application does.
            supplied, _ = manifests.load_inherited(fixture_path('cacheless'), manifests.SOC, manifests.SOC_PATHS,
                                                   ('peripherals',))
            name, device = next(iter(supplied['peripherals'].items()))
            limited = output / 'limited.toml'
            limited.write_text(f'extends = {json.dumps(device["component"])}\n[peripheral_clock]\nmin_hz = 1\nmax_hz = 40000000\n')
            soc = output / 'soc.toml'
            soc.write_text(f'extends = {json.dumps(str(fixture_path("cacheless")))}\n'
                           f'[peripherals.{name}]\ncomponent = {json.dumps(str(limited))}\n')
            # The child workflow invocation must not inherit an enclosing Make
            # invocation's assignments.
            env = {key: value for key, value in os.environ.items()
                   if key not in ('MAKEFLAGS', 'MAKELEVEL', 'MFLAGS')}
            env['PRISM_VERIFY_ROOT'] = str(output / 'verification-store')
            result = subprocess.run([sys.executable, str(ROOT / 'scripts/workflow.py'), 'sim',
                                     str(soc),
                                     f'APP={project / "build/program.elf"}',
                                     'EXPECT=Hello from an independent firmware project!',
                                     'TIMEOUT_MS=20', f'OUTPUT={simulation}'],
                                    cwd=ROOT, env=env, capture_output=True, text=True, timeout=240)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            metadata = json.loads((simulation / 'simulation.json').read_text())
            # Singlecycle inherits the supplied SoC's 100-MHz target_clock_mhz.
            self.assertEqual((metadata['clock_hz'], metadata['peripheral_hz'], metadata['baud']),
                             (100000000, 40000000, 115200))
            # Poison BSS before fresh model runs so only ROM initialization can
            # satisfy the application's zero-value check.
            loader = json.loads((simulation / 'loader/build.json').read_text())
            bss_start, bss_end = struct.unpack_from('<II', (project / 'build/program.bin').read_bytes(), 8)
            ram = simulation / 'application.mem'
            words = ram.read_text().splitlines()
            for address in range(bss_start, bss_end, 4):
                words[(address - loader['ram_base']) // 4] = 'deadbeef'
            ram.write_text('\n'.join(words) + '\n')
            for options, passed, marker in ((['+FINISH_ON_WFI'], True, 'masked-WFI completion'),
                                            (['+EXPECT=never emitted'], False, 'UART transcript:')):
                result = subprocess.run([str(simulation / 'model/simulate'), '+TIMEOUT_MS=20', *options],
                                        cwd=simulation, capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode == 0, passed, result.stdout + result.stderr)
                self.assertIn(marker, result.stdout)
                if not passed:
                    self.assertIn('Hello from an independent firmware project!', result.stdout)


class RunResultTests(unittest.TestCase):
    """Check that a failed application build clears the prior success indicator."""

    def test_invalid_application_clears_the_previous_success_record(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'app'
            output.mkdir()
            result = output / 'simulation.json'
            result.write_text('{"passed": true}\n')
            with patch.dict('os.environ', {'PRISM_VERIFY_ROOT': str(root / 'store')}), \
                    patch.object(sim_app, 'prepare', side_effect=ValueError('invalid application')):
                with self.assertRaisesRegex(ValueError, 'invalid application'):
                    sim_app.simulate(SimpleNamespace(), root / 'app.elf', output)
            self.assertFalse(result.exists())


if __name__ == '__main__':
    unittest.main()
