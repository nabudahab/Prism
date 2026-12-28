"""Check host framing, bridge sessions and descriptors with fragmented serial peers.

The byte-level peer models framing and loader phases. Tests count the host
payload stream and each destination copy; bit timing is exercised by RTL benches.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_uart_bridge"""
import contextlib
import io
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch
import zlib

from scripts.uart_bridge import (ACK, COMMIT, DATA, ERROR, INFO, LOAD, MAX_PAYLOAD,
                                 NACK, RESTART, UART_DATA, BridgeError,
                                 BridgeSession, FrameDecoder, crc16, encode_frame)
from scripts import uart_upload


class BridgePeer:
    """Serial peer returning source events before ACKs and in reversed order."""

    def __init__(self, count=2):
        self.count = count
        self.decoder = FrameDecoder()
        self.output = bytearray()
        self.commands = []
        self.states = ['idle'] * count
        self.partial = [bytearray() for _ in range(count)]
        self.images = [bytearray() for _ in range(count)]
        self.lengths = [0] * count
        self.crcs = [0] * count
        self.valid = 0
        self.reject_crc = 0
        self.closed = False

    def event(self, index, data):
        self.output.extend(encode_frame(UART_DATA, 0, 1 << index, data))

    def close(self):
        self.closed = True

    def write(self, data, timeout):
        frames = self.decoder.feed(data)
        if len(frames) != 1:
            raise AssertionError('One complete command per host write')
        frame = frames[0]
        self.commands.append(frame)
        response = b'\0'
        if frame.opcode == INFO:
            response = struct.pack('<BBBHI', 0, 1, self.count, MAX_PAYLOAD, self.valid)
        elif frame.opcode == LOAD:
            self.valid &= ~frame.mask
            for index in range(self.count):
                if frame.mask & (1 << index):
                    self.states[index] = 'sync'
                    self.partial[index].clear()
                    self.images[index].clear()
        elif frame.opcode == DATA:
            for index in reversed(range(self.count)):
                if not frame.mask & (1 << index):
                    continue
                self.partial[index].extend(frame.payload)
                pending = self.partial[index]
                if self.states[index] == 'sync' and len(pending) == 4:
                    if bytes(pending) != b'PRSM':
                        raise AssertionError('Bad loader marker')
                    pending.clear()
                    self.states[index] = 'header'
                    self.event(index, b'PBL3')
                elif self.states[index] == 'header' and len(pending) == 8:
                    self.lengths[index], self.crcs[index] = struct.unpack('<II', pending)
                    pending.clear()
                    self.states[index] = 'payload'
                    self.event(index, b'H')
                elif self.states[index] == 'payload':
                    self.images[index].extend(pending)
                    pending.clear()
                    if len(self.images[index]) > self.lengths[index]:
                        raise AssertionError('Duplicated payload')
                    if len(self.images[index]) == self.lengths[index]:
                        good = zlib.crc32(self.images[index]) == self.crcs[index]
                        # The loader starts the application immediately after sending K.
                        # Application bytes may share the tagged event and must
                        # survive the host's per-loader CRC barrier.
                        accepted = good and not self.reject_crc & (1 << index)
                        self.event(index, b'K' + f'app{index}\n'.encode() if accepted else b'C')
                        self.states[index] = 'loaded'
        elif frame.opcode == COMMIT:
            if any(self.states[index] != 'loaded' for index in range(self.count) if frame.mask & (1 << index)):
                raise AssertionError('Committed before all loaders finished')
            self.valid |= frame.mask
        elif frame.opcode == RESTART:
            if frame.mask & ~self.valid:
                self.output.extend(encode_frame(NACK, frame.sequence, frame.mask, b'\4'))
                return
            for index in reversed(range(self.count)):
                if frame.mask & (1 << index):
                    self.event(index, f'app{index}\n'.encode())
        else:
            raise AssertionError('Unexpected command')
        self.output.extend(encode_frame(ACK, frame.sequence, frame.mask, response))

    def read_some(self, size=4096, timeout=1):
        # Fragment inside headers, payloads and escaping; batching varies too.
        count = min(size, 7, len(self.output))
        result = bytes(self.output[:count])
        del self.output[:count]
        return result


class FramingTests(unittest.TestCase):
    """Check escaped-frame boundaries, payload limits and CRC rejection."""

    def test_crc_known_vector_and_all_byte_values(self):
        self.assertEqual(crc16(b'123456789'), 0x29B1) # CRC-16/CCITT-FALSE check value
        decoder = FrameDecoder()
        actual = []
        for offset in range(0, 256, MAX_PAYLOAD):
            expected = bytes(range(offset, offset + MAX_PAYLOAD))
            wire = encode_frame(DATA, 0x7E, 0x7D, expected) # delimiter/escape values force header escaping
            frames = []
            for byte in wire:
                frames.extend(decoder.feed(bytes([byte])))
            self.assertEqual(len(frames), 1)
            self.assertEqual((frames[0].sequence, frames[0].mask, frames[0].payload), (0x7E, 0x7D, expected))
            actual.extend(frames[0].payload)
        self.assertEqual(bytes(actual), bytes(range(256)))

    def test_noise_and_shared_adjacent_delimiters(self):
        decoder = FrameDecoder()
        frames = decoder.feed(b'noise' + encode_frame(ACK, 1, 3, b'\0')
                              + encode_frame(UART_DATA, 0, 2, b'hello')[1:] + b'\x7e\x7e')
        self.assertEqual([frame.payload for frame in frames], [b'\0', b'hello'])

    def test_bad_crc_lengths_escape_and_size_fail(self):
        corrupt = bytearray(encode_frame(DATA, 1, 3, b'hello'))
        corrupt[9] ^= 1 # first payload byte, after the delimiter and 8-byte header
        # 75 bytes exceed the 74-byte largest body: 8-byte header, 64-byte payload, 2-byte CRC.
        for wire, message in ((corrupt, 'CRC'), (b'\x7e\1\x7e', 'Truncated'),
                              (b'\x7e\x7d\x7e', 'escape'), (b'\x7e' + b'x' * 75, 'Oversized')):
            with self.subTest(message=message), self.assertRaisesRegex(BridgeError, message):
                FrameDecoder().feed(wire)
        body = struct.pack('<BBIH', DATA, 1, 3, 2) + b'x'
        wire = b'\x7e' + body + struct.pack('<H', crc16(body)) + b'\x7e'
        with self.assertRaisesRegex(BridgeError, 'length'):
            FrameDecoder().feed(wire)

    def test_encode_limits(self):
        for values in ((256, 1, 1, b''), (1, -1, 1, b''), (1, 1, 1 << 32, b''),
                       (1, 1, 1, bytes(65))):
            with self.assertRaises(ValueError):
                encode_frame(*values)


class SessionTests(unittest.TestCase):
    """Check interleaved target bytes, upload barriers and command failure behavior."""

    def session(self):
        peer = BridgePeer()
        return peer, BridgeSession(peer, ('left', 'right'))

    def test_nonfinite_deadlines_are_rejected(self):
        for timeout in (float('nan'), float('inf'), 0, -1):
            with self.subTest(timeout=timeout), self.assertRaisesRegex(ValueError, 'Timeout'):
                BridgeSession(BridgePeer(), ('left',), timeout)

    def test_broadcast_upload_transmits_one_host_copy_and_waits_for_all(self):
        peer, session = self.session()
        image = bytes(range(256)) * 3 + b'\x7e\x7d'
        session.upload(3, image)
        self.assertEqual([bytes(image) for image in peer.images], [image, image])
        data = b''.join(frame.payload for frame in peer.commands if frame.opcode == DATA)
        self.assertEqual(data, b'PRSM' + struct.pack('<II', len(image), zlib.crc32(image)) + image)
        self.assertEqual(peer.commands[-1].opcode, COMMIT)
        self.assertFalse(any(frame.opcode == 5 for frame in peer.commands))
        self.assertTrue(all(frame.mask == 3 for frame in peer.commands if frame.opcode != INFO))
        self.assertEqual(session.read_output(), [('left', b'app0\n'), ('right', b'app1\n')])

    def test_single_destination_upload_keeps_other_private(self):
        peer, session = self.session()
        session.upload(2, b'right application')
        self.assertEqual(peer.images[0], b'')
        self.assertEqual(peer.images[1], b'right application')
        self.assertEqual(peer.valid, 2)
        self.assertEqual(session.read_output(), [('right', b'app1\n')])

    def test_independent_different_images_and_restart(self):
        peer, session = self.session()
        session.upload(1, b'first project')
        session.upload(2, b'another project')
        self.assertEqual([bytes(data) for data in peer.images], [b'first project', b'another project'])
        session.restart(3)
        self.assertEqual(peer.commands[-1].opcode, RESTART)
        self.assertEqual(session.read_output(), [('left', b'app0\n'), ('right', b'app1\n')])

    def test_one_loader_crc_failure_never_commits_the_group(self):
        peer, session = self.session()
        peer.reject_crc = 2
        with self.assertRaisesRegex(BridgeError, 'right.*CRC acceptance'):
            session.upload(3, b'same bytes')
        self.assertFalse(any(frame.opcode == COMMIT for frame in peer.commands))
        self.assertEqual(peer.valid, 0)

    def test_restart_rejects_missing_application_before_reset(self):
        peer, session = self.session()
        with self.assertRaisesRegex(BridgeError, 'not valid'):
            session.restart(3)
        self.assertEqual([frame.opcode for frame in peer.commands], [INFO])

    def test_interleaved_source_events_while_waiting_for_ack(self):
        peer, session = self.session()
        peer.event(1, b'right before ack')
        peer.event(0, b'left before ack')
        session.info()
        self.assertEqual(session.read_exact(0, 15), b'left before ack')
        self.assertEqual(session.read_exact(1, 16), b'right before ack')

    def test_errors_and_invalid_event_sources_fail_explicitly(self):
        for opcode, sequence, mask, payload, message in (
                (ERROR, 0, 2, b'\5', 'right.*overflow'),
                (ERROR, 0, 0, b'\7', 'aborted by reset'),
                (UART_DATA, 0, 3, b'x', 'Unexpected'),
                (UART_DATA, 1, 1, b'x', 'sequence'),
                (UART_DATA, 0, 4, b'x', 'source')):
            peer, session = self.session()
            peer.output.extend(encode_frame(opcode, sequence, mask, payload))
            with self.subTest(message=message), self.assertRaisesRegex(BridgeError, message):
                session.info()

    def test_nack_and_mismatched_ack_are_not_retried(self):
        for frame, message in ((encode_frame(NACK, 1, 0, b'\10'), 'busy'),
                               (encode_frame(ACK, 2, 0, b'\0'), 'Unexpected'),
                               (encode_frame(ACK, 1, 1, b'\0'), 'Unexpected')):
            peer, session = self.session()
            peer.output.extend(frame)
            with self.subTest(message=message), self.assertRaisesRegex(BridgeError, message):
                session.info()
            self.assertEqual(len(peer.commands), 1)

    def test_timeout_does_not_replay_command(self):
        peer, session = self.session()
        with patch.object(peer, 'read_some', return_value=b''), \
             patch('scripts.uart_bridge.time.monotonic', side_effect=[0, 0.1, 1, 2, 16]):
            with self.assertRaisesRegex(TimeoutError, 'not retried'):
                session.info()
        self.assertEqual(len(peer.commands), 1)

    def test_info_mismatch_stops_before_loader_commands(self):
        peer = BridgePeer(1)
        session = BridgeSession(peer, ('left', 'right'))
        with self.assertRaisesRegex(BridgeError, 'descriptor'):
            session.upload(3, b'x')
        self.assertEqual([frame.opcode for frame in peer.commands], [INFO])


class DescriptorAndCliTests(unittest.TestCase):
    """Reject inconsistent target groups and invalid images before serial access."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        names = ['left', 'right']
        self.targets = {}
        self.paths = {}
        for index, name in enumerate(names):
            target = {'schema': 'prism_system_uart_target_v1', 'instance': name,
                      'loader': {'baud': 115200}, 'runtime': {'stack_bytes': 2048},
                      'memory_map': {'storage': {'ram': {'base': 0x80000000, 'bytes': 65536}}},
                      'uart': {'bridge': {'name': 'serial', 'index': index, 'targets': names,
                                          'max_payload': 64, 'version': 1},
                               'rx': {'resource': 'uart_rx', 'bit': 0, 'width': 1, 'port': 'uart_rx'},
                               'tx': {'resource': 'uart_tx', 'bit': 0, 'width': 1, 'port': 'uart_tx'}}}
            path = self.root / f'{name}.json'
            path.write_text(json.dumps(target))
            self.targets[name] = target
            self.paths[name] = path
        self.group = self.root / 'bridge.json'
        self.group.write_text(json.dumps({'schema': 'prism_uart_bridge_target_v1', 'name': 'serial',
                                         'protocol': 1, 'baud': 115200,
                                         'targets': {name: str(path) for name, path in self.paths.items()}}))
        self.image = self.root / 'app.bin'
        from tests.test_uart_upload import application
        target = self.targets[names[0]]
        ram = target['memory_map']['storage']['ram']
        self.image.write_bytes(application(address=ram['base'], capacity=ram['bytes'] - target['runtime']['stack_bytes']))

    def reader(self, path):
        return json.loads(Path(path).read_text())

    def test_default_group_subset_and_single_instance_masks(self):
        self.assertEqual(uart_upload.load_bridge_targets(self.group, reader=self.reader)['mask'], 3)
        self.assertEqual(uart_upload.load_bridge_targets(self.group, 'right', reader=self.reader)['mask'], 2)
        self.assertEqual(uart_upload.load_bridge_targets(self.paths['left'], reader=self.reader)['mask'], 1)
        for names in ('left,left', 'missing', ''):
            with self.subTest(names=names), self.assertRaises(ValueError):
                uart_upload.load_bridge_targets(self.group, names, reader=self.reader)
        with self.assertRaisesRegex(ValueError, 'only its own'):
            uart_upload.load_bridge_targets(self.paths['left'], 'right', reader=self.reader)

    def test_cross_bridge_metadata_and_endpoints_rejected(self):
        for key, value in (('index', 0), ('targets', ['right', 'left']), ('max_payload', 32)):
            target = self.reader(self.paths['right'])
            target['uart']['bridge'][key] = value
            self.paths['right'].write_text(json.dumps(target))
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, 'metadata'):
                uart_upload.load_bridge_targets(self.group, reader=self.reader)
            self.paths['right'].write_text(json.dumps(self.targets['right']))
        target = self.reader(self.paths['right'])
        target['uart']['tx']['resource'] = 'ja'
        self.paths['right'].write_text(json.dumps(target))
        with self.assertRaisesRegex(ValueError, 'physical'):
            uart_upload.load_bridge_targets(self.group, reader=self.reader)

    def test_cli_broadcast_and_per_instance_restart(self):
        from scripts.build import system_boot
        peer = BridgePeer()
        command = ['uart_upload', '--port', 'unused', '--target', str(self.group), '--image', str(self.image)]
        with patch('sys.argv', command), patch.object(system_boot, 'upload_target', side_effect=self.reader), \
             patch.object(uart_upload, 'SerialPort', return_value=peer), contextlib.redirect_stdout(io.StringIO()):
            uart_upload.main()
        self.assertTrue(peer.closed)
        self.assertEqual([bytes(data) for data in peer.images], [self.image.read_bytes(), self.image.read_bytes()])
        peer.output.clear()
        command = ['uart_upload', '--port', 'unused', '--target', str(self.paths['right']), '--restart']
        with patch('sys.argv', command), patch.object(system_boot, 'upload_target', side_effect=self.reader), \
             patch.object(uart_upload, 'SerialPort', return_value=peer), contextlib.redirect_stdout(io.StringIO()):
            uart_upload.main()
        self.assertEqual(peer.commands[-1].opcode, RESTART)
        self.assertEqual(peer.commands[-1].mask, 2)

    def test_cli_interrupt_before_upload_and_during_monitor(self):
        from scripts.build import system_boot
        command = ['uart_upload', '--port', 'unused', '--target', str(self.group),
                   '--image', str(self.image), '--monitor']
        for phase in ('upload', 'monitor'):
            peer = BridgePeer()
            error = io.StringIO()
            with self.subTest(phase=phase), patch('sys.argv', command), \
                    patch.object(system_boot, 'upload_target', side_effect=self.reader), \
                    patch.object(uart_upload, 'SerialPort', return_value=peer), \
                    patch.object(uart_upload, '_monitor_bridge', side_effect=KeyboardInterrupt), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(error):
                if phase == 'upload':
                    with patch.object(BridgeSession, 'upload', side_effect=KeyboardInterrupt):
                        with self.assertRaises(SystemExit) as result:
                            uart_upload.main()
                    self.assertEqual(result.exception.code, 130)
                    self.assertIn('interrupted', error.getvalue().lower())
                else:
                    uart_upload.main()
                    self.assertEqual([bytes(data) for data in peer.images],
                                     [self.image.read_bytes(), self.image.read_bytes()])
                self.assertTrue(peer.closed)

    def test_cli_baud_mismatch_names_target_file(self):
        from scripts.build import system_boot
        standalone = self.reader(self.paths['left'])
        del standalone['uart']['bridge']
        standalone['loader']['baud'] = 57600
        standalone_path = self.root / 'standalone.json'
        standalone_path.write_text(json.dumps(standalone))
        for path, baud in ((self.group, 115200), (self.paths['left'], 115200), (standalone_path, 57600)):
            command = ['uart_upload', '--port', 'unused', '--target', str(path),
                       '--image', str(self.image), '--baud', '9600']
            error = io.StringIO()
            with self.subTest(path=path), patch('sys.argv', command), \
                    patch.object(system_boot, 'upload_target', side_effect=self.reader), \
                    patch.object(uart_upload, 'SerialPort') as serial, contextlib.redirect_stderr(error):
                with self.assertRaises(SystemExit) as result:
                    uart_upload.main()
                self.assertEqual(result.exception.code, 1)
                serial.assert_not_called()
            self.assertIn(f'Requested host baud 9600 does not match the boot service baud {baud} '
                          f'from {path}; remove --baud or pass --baud {baud}', error.getvalue())

    def test_every_selected_image_is_validated_before_port_open(self):
        from scripts.build import system_boot
        target = self.reader(self.paths['right'])
        target['memory_map']['storage']['ram']['bytes'] = 2049
        self.paths['right'].write_text(json.dumps(target))
        command = ['uart_upload', '--port', 'unused', '--target', str(self.group), '--image', str(self.image)]
        error = io.StringIO()
        with patch('sys.argv', command), patch.object(system_boot, 'upload_target', side_effect=self.reader), \
             patch.object(uart_upload, 'SerialPort') as serial, contextlib.redirect_stderr(error):
            with self.assertRaises(SystemExit) as result:
                uart_upload.main()
        self.assertEqual(result.exception.code, 1)
        serial.assert_not_called()
        self.assertIn('preserving loader stack', error.getvalue())

    def test_bridge_reserves_stacks_from_the_memory_map_before_upload(self):
        from scripts.build import system_boot
        target = self.reader(self.paths['right'])
        target['memory_map']['hart_count'] = 2
        self.paths['right'].write_text(json.dumps(target))
        command = ['uart_upload', '--port', 'unused', '--target', str(self.group), '--image', str(self.image)]
        with patch('sys.argv', command), patch.object(system_boot, 'upload_target', side_effect=self.reader), \
             patch.object(uart_upload, 'SerialPort', return_value=BridgePeer()) as serial, \
             contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as result:
                uart_upload.main()
        self.assertEqual(result.exception.code, 1)
        serial.assert_not_called()

    def test_equal_image_limits_do_not_make_different_stack_layouts_interchangeable(self):
        from scripts.build import system_boot
        command = ['uart_upload', '--port', 'unused', '--target', str(self.group)]
        left = self.targets['left']
        size = left['memory_map']['storage']['ram']['bytes']
        stack = left['runtime']['stack_bytes']
        # Each target leaves the same number of bytes below its stacks.
        for harts, ram_bytes, stack_bytes in ((2, size, stack // 2), (1, size + stack, 2 * stack)):
            with self.subTest(harts=harts, ram_bytes=ram_bytes):
                target = self.reader(self.paths['right'])
                target['memory_map']['hart_count'] = harts
                target['memory_map']['storage']['ram']['bytes'] = ram_bytes
                target['runtime']['stack_bytes'] = stack_bytes
                self.paths['right'].write_text(json.dumps(target))
                peer = BridgePeer()
                errors = io.StringIO()
                with patch.object(system_boot, 'upload_target', side_effect=self.reader), \
                     patch.object(uart_upload, 'SerialPort', return_value=peer) as serial, \
                     contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(errors):
                    upload = command + ['--image', str(self.image)]
                    with patch('sys.argv', upload), self.assertRaises(SystemExit) as result:
                        uart_upload.main()
                    self.assertEqual(result.exception.code, 1)
                    self.assertIn('hart count', errors.getvalue())
                    serial.assert_not_called()
                    for name in self.paths:
                        with patch('sys.argv', upload + ['--instances', name]):
                            uart_upload.main()
                    with patch('sys.argv', command + ['--restart']):
                        uart_upload.main()
                self.assertEqual(peer.commands[-1].opcode, RESTART)
                self.assertEqual(peer.commands[-1].mask, 3)

    def test_malformed_metadata_is_rejected_before_port_open(self):
        from scripts.build import system_boot
        for mutation in ('index', 'targets', 'version', 'max_payload', 'baud', 'width', 'endpoint'):
            target = json.loads(json.dumps(self.targets['right']))
            if mutation == 'index':
                target['uart']['bridge']['index'] = True
            elif mutation == 'targets':
                target['uart']['bridge']['targets'] = None
            elif mutation == 'version':
                target['uart']['bridge']['version'] = True
            elif mutation == 'max_payload':
                target['uart']['bridge']['max_payload'] = 64.0
            elif mutation == 'baud':
                target['loader']['baud'] = 115200.0
            elif mutation == 'width':
                target['uart']['rx']['width'] = True
            else:
                target['uart']['rx'] = []
            self.paths['right'].write_text(json.dumps(target))
            command = ['uart_upload', '--port', 'unused', '--target', str(self.group), '--image', str(self.image)]
            with self.subTest(mutation=mutation), patch('sys.argv', command), \
                 patch.object(system_boot, 'upload_target', side_effect=self.reader), \
                 patch.object(uart_upload, 'SerialPort', side_effect=OSError) as serial, contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as result:
                    uart_upload.main()
                self.assertEqual(result.exception.code, 1)
                serial.assert_not_called()

    def test_restart_requires_bridge_and_disallows_image(self):
        for args in (['--restart'], ['--restart', '--image', str(self.image)], []):
            with self.subTest(args=args), patch('sys.argv', ['uart_upload', '--port', 'unused', *args]), \
                 patch.object(uart_upload, 'SerialPort') as serial, contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    uart_upload.main()
                serial.assert_not_called()


if __name__ == '__main__':
    unittest.main()
