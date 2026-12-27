"""Frame buffered UART bridge commands and run stop-and-wait host sessions.

Imported by uart_upload and SDK clients with a serial transport and ordered
target names. Returns ACKs and source-tagged byte queues; malformed frames,
responses, overflow and deadlines fail the session. Keep one command outstanding:
a lost ACK leaves execution uncertain, so replay could duplicate bytes or resets.
The wire format and status codes are specified in
docs/uart_upload.md#bridge-protocol and implemented by
source/system/uart_bridge/rtl/uart_bridge.sv."""
from collections import deque
from dataclasses import dataclass
import binascii
import math
import struct
import time
import zlib

# A byte equal to DELIMITER or ESCAPE inside a frame is sent as ESCAPE, byte ^ 0x20.
DELIMITER = 0x7E
ESCAPE = 0x7D
MAX_PAYLOAD = 64
# opcode, sequence, 32-bit target mask, payload length; then payload and CRC16.
HEADER = struct.Struct('<BBIH')
# Host commands. DATA is the RTL's SEND; opcode 5 is unassigned.
INFO, DATA, LOAD, COMMIT = range(1, 5)
RESTART = 6
# Bridge frames. UART_DATA (RTL BYTES) and ERROR (RTL FAULT) are unsolicited
# events with sequence 0 and a source mask.
ACK, NACK, UART_DATA, ERROR = range(0x80, 0x84)
STATUS = {1: 'bad frame CRC', 2: 'malformed frame', 3: 'invalid command, mask or length',
          4: 'application is not valid', 5: 'UART buffer overflow', 6: 'UART framing error',
          7: 'command aborted by reset', 8: 'bridge busy'}


class BridgeError(ValueError):
    """A transport failure whose command must not be automatically replayed."""


@dataclass(frozen=True)
class Frame:
    opcode: int
    sequence: int
    mask: int
    payload: bytes


def check_timeout(timeout):
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError('Timeout must be positive and finite')


def crc16(data):
    """CRC16-CCITT-FALSE, initial 0xffff; frame stores the result little endian."""
    return binascii.crc_hqx(data, 0xFFFF)


def encode_frame(opcode, sequence, mask, payload=b''):
    payload = bytes(payload)
    if not 0 <= opcode <= 255 or not 0 <= sequence <= 255 or not 0 <= mask <= 0xFFFFFFFF:
        raise ValueError('UART bridge header field is out of range')
    if len(payload) > MAX_PAYLOAD:
        raise ValueError(f'UART bridge payload exceeds {MAX_PAYLOAD} bytes')
    body = HEADER.pack(opcode, sequence, mask, len(payload)) + payload
    body += struct.pack('<H', crc16(body))
    escaped = bytearray([DELIMITER])
    for value in body:
        if value in (DELIMITER, ESCAPE):
            escaped.extend((ESCAPE, value ^ 0x20))
        else:
            escaped.append(value)
    escaped.append(DELIMITER)
    return bytes(escaped)


class FrameDecoder:
    """Incremental bounded decoder; adjacent frames may share a delimiter.

    Noise before the first delimiter is ignored. Once a frame starts, malformed
    length, escaping or CRC terminates the host session rather than hiding loss.
    """

    def __init__(self):
        self.active = False
        self.escaped = False
        self.body = bytearray()

    def feed(self, data):
        result = []
        for value in data:
            if value == DELIMITER:
                if self.escaped:
                    raise BridgeError('UART bridge frame ended inside an escape')
                if self.active and self.body:
                    body = bytes(self.body)
                    self.body.clear()
                    if len(body) < HEADER.size + 2:
                        raise BridgeError('Truncated UART bridge frame')
                    opcode, sequence, mask, size = HEADER.unpack_from(body)
                    if size > MAX_PAYLOAD or len(body) != HEADER.size + size + 2:
                        raise BridgeError('Invalid UART bridge frame length')
                    if crc16(body[:-2]) != struct.unpack_from('<H', body, len(body) - 2)[0]:
                        raise BridgeError('UART bridge response CRC mismatch')
                    result.append(Frame(opcode, sequence, mask, body[HEADER.size:-2]))
                self.active = True
            elif self.active:
                if self.escaped:
                    self.body.append(value ^ 0x20)
                    self.escaped = False
                elif value == ESCAPE:
                    self.escaped = True
                else:
                    self.body.append(value)
                if len(self.body) > HEADER.size + MAX_PAYLOAD + 2:
                    raise BridgeError('Oversized UART bridge frame')
        return result


class BridgeSession:
    """One physical serial endpoint with independent per-instance byte queues."""

    def __init__(self, port, targets, timeout=15):
        self.targets = tuple(targets)
        if not self.targets or len(self.targets) > 32 or len(set(self.targets)) != len(self.targets):
            raise ValueError('UART bridge requires 1..32 uniquely named targets')
        check_timeout(timeout)
        self.port, self.timeout = port, timeout
        self.mask = (1 << len(self.targets)) - 1
        self.sequence = 0
        self.decoder = FrameDecoder()
        self.frames = deque()
        self.received = [bytearray() for _ in self.targets]

    def _remaining(self, deadline):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError('UART bridge timed out; command was not retried and target state may have changed')
        return remaining

    def _frame(self, deadline):
        while not self.frames:
            data = self.port.read_some(timeout=self._remaining(deadline))
            if data:
                self.frames.extend(self.decoder.feed(data))
        return self.frames.popleft()

    def _event(self, frame):
        if frame.sequence != 0 or frame.mask & ~self.mask:
            raise BridgeError('Invalid UART bridge event source or sequence')
        if frame.opcode == ERROR:
            if len(frame.payload) != 1:
                raise BridgeError('Malformed UART bridge error event')
            names = ', '.join(name for index, name in enumerate(self.targets) if frame.mask & (1 << index))
            raise BridgeError(f'UART bridge error ({names or "bridge"}): '
                              + STATUS.get(frame.payload[0], f'unknown status {frame.payload[0]}'))
        if frame.opcode != UART_DATA or not frame.mask or frame.mask & (frame.mask - 1) or not frame.payload:
            raise BridgeError('Unexpected UART bridge event')
        index = frame.mask.bit_length() - 1
        queue = self.received[index]
        # Bound host memory at 1 MiB of unread output per target.
        if len(queue) + len(frame.payload) > 1024 * 1024:
            raise BridgeError(f'Host receive queue overflow for {self.targets[index]}')
        queue.extend(frame.payload)

    def command(self, opcode, mask=0, payload=b''):
        """Send once and collect interleaved events until the matching response or deadline."""
        if mask & ~self.mask or mask < 0:
            raise ValueError('UART bridge destination mask is out of range')
        self.sequence = (self.sequence + 1) & 255
        sequence = self.sequence
        deadline = time.monotonic() + self.timeout
        self.port.write(encode_frame(opcode, sequence, mask, payload), self._remaining(deadline))
        while True:
            frame = self._frame(deadline)
            if frame.opcode in (UART_DATA, ERROR):
                self._event(frame)
                continue
            if frame.opcode not in (ACK, NACK) or frame.sequence != sequence or frame.mask != mask:
                raise BridgeError('Unexpected UART bridge command response; command was not retried')
            if not frame.payload:
                raise BridgeError('UART bridge command response has no status')
            status = frame.payload[0]
            if frame.opcode == NACK or status:
                raise BridgeError('UART bridge rejected command: ' + STATUS.get(status, f'unknown status {status}'))
            if opcode != INFO and len(frame.payload) != 1:
                raise BridgeError('Malformed UART bridge command ACK')
            return frame.payload

    def info(self):
        payload = self.command(INFO)
        if len(payload) != 9:
            raise BridgeError('Malformed UART bridge INFO response')
        # status, version, target count, MAX_PAYLOAD (16-bit), committed-application mask
        _, version, count, limit, valid = struct.unpack('<BBBHI', payload)
        if version != 1 or count != len(self.targets) or limit != MAX_PAYLOAD or valid & ~self.mask:
            raise BridgeError('UART bridge INFO does not match the selected hardware descriptor')
        return {'version': version, 'target_count': count, 'max_payload': limit, 'valid_mask': valid}

    def send(self, mask, data):
        if not mask or mask & ~self.mask:
            raise ValueError('Select at least one valid UART bridge destination')
        for offset in range(0, len(data), MAX_PAYLOAD):
            self.command(DATA, mask, data[offset:offset + MAX_PAYLOAD])

    def read_exact(self, index, size):
        if not 0 <= index < len(self.targets) or size < 0:
            raise ValueError('Invalid UART bridge read')
        deadline = time.monotonic() + self.timeout
        queue = self.received[index]
        while len(queue) < size:
            self._event(self._frame(deadline))
        result = bytes(queue[:size])
        del queue[:size]
        return result

    def _expect(self, mask, expected, phase):
        for index, name in enumerate(self.targets):
            if mask & (1 << index):
                actual = self.read_exact(index, len(expected))
                if actual != expected:
                    raise BridgeError(f'{name}: {phase} expected {expected!r}, received {actual!r}')

    def upload(self, mask, image):
        """Upload image to the selected loaders, then mark their applications valid with COMMIT.

        LOAD resets the targets into their boot services. Each selected loader
        must answer PRSM with PBL3, the length/CRC32 header with H and the image
        with K before COMMIT is sent.
        """
        if not image or not mask or mask & ~self.mask:
            raise ValueError('Upload requires an image and valid destinations')
        self.info()
        self.command(LOAD, mask)
        for index in range(len(self.targets)):
            if mask & (1 << index):
                self.received[index].clear()
        self.send(mask, b'PRSM')
        self._expect(mask, b'PBL3', 'loader synchronization')
        self.send(mask, struct.pack('<II', len(image), zlib.crc32(image)))
        self._expect(mask, b'H', 'header acceptance')
        self.send(mask, image)
        self._expect(mask, b'K', 'received-byte CRC acceptance')
        self.command(COMMIT, mask)

    def restart(self, mask):
        if not mask or mask & ~self.mask:
            raise ValueError('Restart requires valid destinations')
        valid = self.info()['valid_mask']
        if mask & ~valid:
            raise BridgeError('Selected application is not valid; upload it before restarting')
        for index in range(len(self.targets)):
            if mask & (1 << index):
                self.received[index].clear()
        self.command(RESTART, mask)

    def read_output(self):
        """Return available tagged output, waiting up to the session timeout."""
        if not any(self.received):
            deadline = time.monotonic() + self.timeout
            self._event(self._frame(deadline))
        result = []
        for index, queue in enumerate(self.received):
            if queue:
                result.append((self.targets[index], bytes(queue)))
                queue.clear()
        return result
