"""Exercise ELF safety, portable serial behavior and POSIX PTY integration.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_uart_upload"""

import contextlib
import io
import json
import os
from pathlib import Path
try:
    import pty
except ImportError:
    pty = None
import struct
import tempfile
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import MagicMock
from unittest.mock import patch
import zlib

from tests.soc_inputs import fixture_input
from scripts.uart_upload import SerialPort, load_image, upload, main

BASE = 0x80000000
CAPACITY = 60 * 1024


def application(size=64, address=BASE, *, capacity=CAPACITY):
    """Return a size-byte prism_ram_app_v4 image (boot/image.h) linked at address.

    Entry, timer, software and dispatcher point past the 36-byte header.
    BSS occupies four bytes after the image, and stack_bottom is address + capacity."""
    return struct.pack('<4s8I', b'PRM4', address + size, address + size,
                       address + size + 4, address + capacity, *([address + 36] * 4)) + b'code' + bytes(size - 40)


def elf(payload=None, memsize=None, address=BASE, *, capacity=CAPACITY, entry=None, extra=()):
    """Return an ELF32 RISC-V (e_machine 243) executable with RWX PT_LOAD segments.

    Each extra segment gives its virtual and physical addresses, bytes and memory size."""
    payload = application(address=address, capacity=capacity) if payload is None else payload
    memsize = len(payload) + 4 if memsize is None else memsize
    entry = address + 36 if entry is None else entry
    ident = b'\x7fELF\x01\x01\x01' + bytes(9)
    segments = [(address, address, payload, memsize), *extra]
    header = struct.pack('<16sHHIIIIIHHHHHH', ident, 2, 243, 1, entry, 52, 0, 0, 52, 32, len(segments), 0, 0, 0)
    offset = len(header) + 32 * len(segments)
    contents = b''
    for virtual, physical, part, length in segments:
        header += struct.pack('<IIIIIIII', 1, offset + len(contents), virtual, physical, len(part), length, 7, 4)
        contents += part
    return header + contents


class ImageTests(unittest.TestCase):
    """Check ELF flattening and application-header/stack bounds before upload."""

    def load(self, data):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'app'
            path.write_bytes(data)
            return load_image(path, BASE, CAPACITY)

    def test_elf_upload_omits_bss(self):
        self.assertEqual(self.load(elf()), application())

    def test_bss_uses_only_its_run_address(self):
        self.assertEqual(self.load(elf(extra=[(BASE + 128, 0, b'', 8)])), application())
        with self.assertRaises(ValueError):
            self.load(elf(extra=[(BASE + CAPACITY, 0, b'', 8)]))

    def test_file_backed_segment_requires_space_in_memory(self):
        with self.assertRaises(ValueError):
            self.load(elf(extra=[(BASE + 128, BASE + 64, b'data', 0)]))

    def test_load_aliases_must_agree_on_every_shared_byte(self):
        self.assertEqual(self.load(elf(extra=[(BASE + 128, BASE + 36, b'code', 4)])), application())
        with self.assertRaises(ValueError):
            self.load(elf(extra=[(BASE + 128, BASE + 36, b'data', 4)]))

    def test_gaps_and_partial_overlaps_follow_load_address_order(self):
        expected = application(80)[:60] + b'moretext' + bytes(8) + b'last'
        extra = [(BASE + 128, BASE + 76, b'last', 4),
                 (BASE + 144, BASE + 60, b'moretext', 8)]
        self.assertEqual(self.load(elf(payload=expected[:64], extra=extra)), expected)

    def test_invalid_elf_version_and_header_size(self):
        for index in (6, 20, 40):
            with self.subTest(index=index), self.assertRaises(ValueError):
                data = bytearray(elf())
                data[index] = 0
                self.load(data)

    def test_reject_stack_overlap_and_bad_segments(self):
        for data in (elf(memsize=CAPACITY + 1), elf(address=BASE + 4), elf(memsize=2), elf()[:-1], b'', b'x' * (CAPACITY + 1)):
            with self.subTest(size=len(data)), self.assertRaises(ValueError):
                self.load(data)

    def test_data_load_address_differs_from_writable_run_address(self):
        data = bytearray(elf())
        # p_vaddr may differ from p_paddr for the SDK's initialized data.
        struct.pack_into('<I', data, 84 - 32 + 8, BASE + 128)
        self.assertEqual(self.load(data), application())
        for offset, value in ((84 - 32 + 8, BASE + CAPACITY),
                              (84 - 32 + 12, BASE - 4),
                              (84 - 32 + 12, BASE + CAPACITY - 32)):
            malformed = bytearray(data)
            struct.pack_into('<I', malformed, offset, value)
            with self.subTest(offset=offset, value=value), self.assertRaises(ValueError):
                self.load(malformed)

    def test_raw_capacity_boundary(self):
        data = application(CAPACITY - 4)
        self.assertEqual(self.load(data), data)

    def test_rejects_legacy_and_malformed_handoff_headers(self):
        with self.assertRaisesRegex(ValueError, 'application header'):
            self.load(b'old startup code')
        with self.assertRaisesRegex(ValueError, 'prism_ram_app_v4 application header magic'):
            self.load(b'PRM3' + application()[4:])
        for index, value in ((1, BASE + 68), (2, BASE), (3, BASE + CAPACITY + 4),
                             (4, BASE), (5, BASE), (5, BASE + 37), (6, 0), (7, 0), (8, BASE + CAPACITY)):
            data = bytearray(application())
            struct.pack_into('<I', data, index * 4, value)
            with self.subTest(word=index), self.assertRaisesRegex(ValueError, 'header'):
                self.load(data)

    def test_selected_target_rejects_wrong_entry_before_opening_port(self):
        # The exported target's relocated map must govern validation, even when
        # the ELF would fit the supplied map's RAM window.
        from scripts.software_target import export
        root = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            memory = temporary / 'memory.toml'
            original = (fixture_input('scalar', 'memory')).read_text()
            self.assertEqual(original.count('ram_base = 0x80000000'), 1)
            memory.write_text(original.replace('ram_base = 0x80000000', 'ram_base = 0xa0000000'))
            # Region register references stay relative to the copied map.
            (temporary / 'peripherals').symlink_to(root / 'source/soc/peripherals', target_is_directory=True)
            export(memory, 'rv32i_zicsr_zifencei', temporary / 'target')
            image = temporary / 'wrong.elf'
            image.write_bytes(elf())
            error = io.StringIO()
            with patch('sys.argv', ['uart_upload.py', '--software-target', str(temporary / 'target/software-target.json'),
                                    '--port', 'unused', '--image', str(image)]), \
                    patch('scripts.uart_upload.SerialPort') as serial, contextlib.redirect_stderr(error):
                with self.assertRaises(SystemExit) as failure:
                    main()
                self.assertEqual(failure.exception.code, 1)
                serial.assert_not_called()
            self.assertIn('application RAM at 0xa0000000', error.getvalue())


class PortableTransportTests(unittest.TestCase):
    """Check serial configuration, fragmented IO and deadlines with a PySerial mock."""

    def port(self):
        connection = MagicMock()
        module = SimpleNamespace(EIGHTBITS=8, PARITY_NONE='N', STOPBITS_ONE=1,
                                 SerialTimeoutException=type('SerialTimeoutException', (OSError,), {}),
                                 serial_for_url=MagicMock(return_value=connection))
        with patch.dict('sys.modules', {'serial': module}):
            port = SerialPort('COM7', 115200)
        return port, connection, module

    def test_explicit_configuration_does_not_require_posix_file_descriptor(self):
        port, connection, module = self.port()
        module.serial_for_url.assert_called_once_with(
            'COM7', baudrate=115200, bytesize=8, parity='N', stopbits=1,
            timeout=0, write_timeout=0, xonxoff=False, rtscts=False,
            dsrdtr=False, do_not_open=True)
        self.assertFalse(connection.rts)
        self.assertFalse(connection.dtr)
        connection.open.assert_called_once_with()
        connection.reset_input_buffer.assert_called_once_with()
        connection.reset_output_buffer.assert_called_once_with()
        port.close()
        connection.close.assert_called_once_with()

    def test_fragmented_reads_and_partial_writes(self):
        port, connection, _ = self.port()
        connection.read.side_effect = [b'PB', b'L', b'3']
        self.assertEqual(port.read_exact(4, 1), b'PBL3')
        self.assertEqual([call.args[0] for call in connection.read.call_args_list], [4, 2, 1])
        written = bytearray()
        def partial_write(data):
            count = min(2, len(data))
            written.extend(data[:count])
            return count
        connection.write.side_effect = partial_write
        port.write(b'firmware', 1)
        self.assertEqual(written, b'firmware')
        self.assertEqual(connection.write.call_count, 4)

    def test_transport_deadlines_and_serial_write_timeout(self):
        port, connection, module = self.port()
        with patch('scripts.uart_upload.time.monotonic', side_effect=[0, 2]):
            with self.assertRaisesRegex(TimeoutError, 'reset button'):
                port.read_exact(1, 1)
        connection.read.assert_not_called()
        with patch('scripts.uart_upload.time.monotonic', side_effect=[0, 2]):
            with self.assertRaisesRegex(TimeoutError, 'write timed out'):
                port.write(b'x', 1)
        connection.write.side_effect = module.SerialTimeoutException('timed out')
        with self.assertRaisesRegex(TimeoutError, 'write timed out'):
            port.write(b'x', 1)

    def test_monitor_reads_available_bytes_without_select(self):
        port, connection, _ = self.port()
        connection.read.side_effect = [b'H', b'ello']
        connection.in_waiting = 4
        self.assertEqual(port.read_some(), b'Hello')
        self.assertEqual([call.args[0] for call in connection.read.call_args_list], [1, 4])

    def test_large_image_write_includes_wire_time(self):
        image = bytes(200_000)
        for baud in (115200, 57600):
            with self.subTest(baud=baud):
                port = MagicMock()
                port.read_exact.side_effect = [b'PBL3', b'H', b'K']
                upload(port, image, timeout=15, baud=baud)
                self.assertEqual([call.args[1] for call in port.write.call_args_list],
                                 [15, 15, 15 + len(image) * 10 / baud])
                # The loader checks the CRC after the last byte, before its K.
                self.assertEqual([call.args[1] for call in port.read_exact.call_args_list],
                                 [15, 15, 15 + len(image) * 10 / baud])

    def test_malformed_system_target_reports_a_diagnostic_before_opening_port(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'target.json'
            command = ['uart_upload.py', '--target', str(path), '--image', 'app.elf', '--port', 'COM7']
            for runtime in (None, {'application_abi': 'prism_ram_app_v4'}):
                path.write_text(json.dumps({'schema': 'prism_system_uart_target_v1', 'runtime': runtime}))
                error = io.StringIO()
                with self.subTest(runtime=runtime), patch('sys.argv', command), \
                        patch('scripts.uart_upload.SerialPort') as serial, \
                        contextlib.redirect_stderr(error), self.assertRaises(SystemExit) as failure:
                    main()
                self.assertEqual(failure.exception.code, 1)
                self.assertIn('target', error.getvalue())
                serial.assert_not_called()

    def test_invalid_deadline_rejected_before_upload(self):
        for seconds in ('nan', 'inf', '0', '-1'):
            with self.subTest(seconds=seconds):
                port = MagicMock()
                port.read_exact.side_effect = [b'PBL3', b'H', b'K']
                with self.assertRaisesRegex(ValueError, 'Timeout'):
                    upload(port, application(), timeout=float(seconds))
                port.write.assert_not_called()

    def test_invalid_timeout_precedes_target_access(self):
        command = ['uart_upload.py', '--software-target', 'target.json', '--image', 'app.elf',
                   '--port', 'COM7', '--timeout', 'nan']
        error = io.StringIO()
        with patch('sys.argv', command), contextlib.redirect_stderr(error), \
                patch('scripts.software_target.read_target', side_effect=OSError) as read, \
                self.assertRaises(SystemExit):
            main()
        read.assert_not_called()
        self.assertIn('Timeout', error.getvalue())

    def test_standalone_baud_mismatch_rejected_before_opening_port(self):
        error = io.StringIO()
        command = ['uart_upload.py', '--software-target', 'target.json',
                   '--image', 'app.elf', '--port', 'COM7', '--baud', '9600']
        target = {'runtime': {'stack_bytes': 2048},
                  'memory_map': {'storage': {'ram': {'base': BASE, 'bytes': CAPACITY + 2048}}}}
        with patch('sys.argv', command), patch('scripts.software_target.read_target', return_value=target), \
                patch('scripts.uart_upload.load_image', return_value=application()), \
                patch('scripts.uart_upload.SerialPort') as serial, \
                contextlib.redirect_stderr(error):
            with self.assertRaises(SystemExit) as result:
                main()
            self.assertEqual(result.exception.code, 1)
            serial.assert_not_called()
        self.assertIn('Requested host baud 9600; Prism boot services listen at 115200 baud', error.getvalue())
        self.assertIn('set when the boot ROM is built; it cannot be changed from the application', error.getvalue())
        self.assertIn('Set upload_speed = 115200 in platformio.ini, or drop --baud', error.getvalue())

    def test_interrupt_is_success_only_during_monitoring(self):
        command = ['uart_upload.py', '--software-target', 'target.json',
                   '--image', 'app.elf', '--port', 'COM7', '--monitor']
        target = {'runtime': {'stack_bytes': 2048},
                  'memory_map': {'storage': {'ram': {'base': BASE, 'bytes': CAPACITY + 2048}}}}
        for phase in ('write', 'read_some'):
            port = MagicMock()
            port.read_exact.side_effect = [b'PBL3', b'H', b'K']
            getattr(port, phase).side_effect = KeyboardInterrupt
            error = io.StringIO()
            with self.subTest(phase=phase), patch('sys.argv', command), \
                    patch('scripts.software_target.read_target', return_value=target), \
                    patch('scripts.uart_upload.load_image', return_value=application()), \
                    patch('scripts.uart_upload.SerialPort', return_value=port), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(error):
                if phase == 'write':
                    with self.assertRaises(SystemExit) as result:
                        main()
                    self.assertEqual(result.exception.code, 130)
                    self.assertIn('interrupted', error.getvalue().lower())
                else:
                    main()
                port.close.assert_called_once_with()

    def test_first_sync_reports_unexpected_response_without_sending_header(self):
        port, connection, _ = self.port()
        connection.read.return_value = b'A\x00\xffZ'
        connection.write.side_effect = lambda data: len(data)
        with self.assertRaisesRegex(ValueError, 'waiting for PBL3 after PRSM') as error:
            upload(port, b'image', 1)
        self.assertIn('received 64 bytes: hex=[41 00 ff 5a 41', str(error.exception))
        connection.write.assert_called_once()
        self.assertEqual(bytes(connection.write.call_args.args[0]), b'PRSM')

    def test_first_sync_skips_stray_bytes_before_reply(self):
        # An earlier application's newline reached the host before the boot service's reply.
        port = MagicMock()
        port.read_exact.side_effect = [b'\nPBL', b'3', b'H', b'K']
        upload(port, b'image', 1)
        self.assertEqual(port.write.call_args_list[1].args[0], struct.pack('<II', 5, zlib.crc32(b'image')))

    def test_stray_sync_bytes_share_one_reply_deadline(self):
        port = MagicMock()
        port.read_exact.side_effect = [b'nois', b'e', b'P', b'B', b'L', b'3', b'H', b'K']
        with patch('scripts.uart_upload.time.monotonic', side_effect=[0, 0.5, 1.1]):
            with self.assertRaisesRegex(TimeoutError, r'ASCII=\[noise\]'):
                upload(port, b'image', 1)
        self.assertEqual([call.args for call in port.read_exact.call_args_list], [(4, 1), (1, 0.5)])
        port.write.assert_called_once_with(b'PRSM', 1)

    def test_first_sync_timeout_reports_response(self):
        for response, times, diagnostic in (
                (b'PB', [0, 0, 0, 0, 0, 2], 'received 2 bytes: hex=[50 42] ASCII=[PB]'),
                (b'', [0, 0, 0, 0, 2], 'received 0 bytes: hex=[] ASCII=[]')):
            with self.subTest(response=response):
                port, connection, _ = self.port()
                connection.read.return_value = response
                connection.write.side_effect = lambda data: len(data)
                with patch('scripts.uart_upload.time.monotonic', side_effect=times):
                    with self.assertRaisesRegex(TimeoutError, 'waiting for PBL3 after PRSM') as error:
                        upload(port, b'image', 1)
                self.assertIn(diagnostic, str(error.exception))
                self.assertIn('reset button', str(error.exception))
                connection.write.assert_called_once()
                if not response:
                    connection.read.assert_not_called()

    def test_packaged_uploader_requires_standalone_target_for_hardware_options(self):
        # A target selection is required; a SoC name is not a target.
        with tempfile.TemporaryDirectory() as directory:
            for selection, status in (([], 2), (['--config', 'base'], 2), (['--target', 'board.json'], 1)):
                error = io.StringIO()
                with self.subTest(selection=selection), \
                        patch('scripts.uart_upload.ROOT', Path(directory)), \
                        patch('sys.argv', ['uart_upload.py', '--port', 'COM7', '--image', 'app.elf', *selection]), \
                        contextlib.redirect_stderr(error):
                    with self.assertRaises(SystemExit) as result:
                        main()
                    self.assertEqual(result.exception.code, status)
                    self.assertIn('--software-target', error.getvalue())

    def test_missing_pyserial_has_actionable_error(self):
        with patch.dict('sys.modules', {'serial': None}):
            with self.assertRaisesRegex(ValueError, 'pip install pyserial'):
                SerialPort('COM7', 115200)


@unittest.skipIf(pty is None, 'POSIX pseudo-terminal unavailable')
class TransportTests(unittest.TestCase):
    """Exercise loader handshakes and rejection paths through a POSIX pseudo-terminal."""

    def exchange(self, status=b'K', reject_header=False):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        image = bytes(range(256)) * 247 + b'end'
        errors = []

        def read(size):
            result = bytearray()
            while len(result) < size:
                result.extend(os.read(master, size - len(result)))
            return bytes(result)

        def device():
            try:
                self.assertEqual(read(4), b'PRSM')
                # Exercise host framing even when the reply arrives in fragments.
                for byte in b'PBL3':
                    os.write(master, bytes([byte]))
                length, crc = struct.unpack('<II', read(8))
                self.assertEqual(length, len(image))
                self.assertEqual(crc, zlib.crc32(image))
                os.write(master, b'L' if reject_header else b'H')
                if reject_header:
                    return
                self.assertEqual(read(length), image)
                os.write(master, status)
            except BaseException as error:
                errors.append(error)

        with contextlib.closing(SerialPort(os.ttyname(slave), 115200)) as port, \
                patch.object(port, 'write', wraps=port.write) as write:
            worker = threading.Thread(target=device, daemon=True)
            worker.start()
            try:
                upload(port, image, timeout=2)
            finally:
                worker.join(timeout=3)
                self.assertFalse(worker.is_alive(), 'mock device did not finish')
                if errors:
                    raise errors[0]
                if reject_header:
                    header = struct.pack('<II', len(image), zlib.crc32(image))
                    self.assertEqual([call.args[0] for call in write.call_args_list], [b'PRSM', header])

    def test_real_posix_transfer(self):
        """A PTY peer receives exactly the framed payload and CRC before acknowledging acceptance."""
        self.exchange()

    def test_crc_failure_is_reported(self):
        with self.assertRaisesRegex(ValueError, 'Upload rejected'):
            self.exchange(status=b'C')

    def test_length_failure_stops_before_payload(self):
        with self.assertRaisesRegex(ValueError, 'rejected header'):
            self.exchange(reject_header=True)



if __name__ == '__main__':
    unittest.main()
