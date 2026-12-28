#!/usr/bin/env python3
"""Upload a RAM ELF/binary through PySerial to the Prism UART boot service.

Run: make upload SOC.toml|SYSTEM.toml APP=FILE PORT=DEVICE [INSTANCE=NAME] [MONITOR=1], or
     python3 scripts/uart_upload.py --port DEVICE --image FILE --software-target JSON
     python3 scripts/uart_upload.py --port DEVICE --image FILE --target JSON [--instances A,B] [--monitor]
     python3 scripts/uart_upload.py --port DEVICE --restart --target BRIDGE_JSON
--software-target works in the packaged SDK; --target (generated per-instance
or bridge-group descriptors, which also allow --restart) needs a Prism
checkout. Validates image headers, bounds and target metadata before opening
the port; checks loader acceptance and CRC status, with optional UART
monitoring. The application header layout is boot/image.h."""
import argparse
import contextlib
import json
from pathlib import Path
import struct
import sys
import time
import zlib
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from scripts.uart_bridge import check_timeout

BOOT_SERVICE_BAUD = 115200


def load_image(path, ram_base, capacity):
    """Flatten file-backed ELF segments at RAM origin, then validate the application header."""
    data = Path(path).read_bytes()
    entry = None
    if data.startswith(b'\x7fELF'):
        if len(data) < 52 or data[4:7] != b'\x01\x01\x01':
            raise ValueError('Expected little-endian ELF32')
        # ELF32 file header; e_type 2 is ET_EXEC and e_machine 243 is EM_RISCV.
        header = struct.unpack_from('<16sHHIIIIIHHHHHH', data)
        if header[1] != 2 or header[2] != 243 or not ram_base <= header[4] < ram_base + capacity:
            raise ValueError(f'Expected RISC-V executable with entry in application RAM at 0x{ram_base:08x}')
        entry = header[4]
        phoff, entsize, count = header[5], header[9], header[10]
        # 32 bytes is the ELF32 program-header size; type 1 is PT_LOAD.
        if (header[3] != 1 or header[8] < 52 or phoff < header[8] or
                entsize != 32 or not count or phoff + entsize * count > len(data)):
            raise ValueError('Invalid ELF program headers')
        segments = []
        for i in range(count):
            kind, off, addr, physical, size, memsize, flags, align = struct.unpack_from('<IIIIIIII', data, phoff + i * entsize)
            if kind != 1 or not (memsize or size):
                continue
            if (size > memsize or addr < ram_base or addr + memsize > ram_base + capacity or
                    (size and (off + size > len(data) or physical < ram_base or
                               physical + size > ram_base + capacity))):
                raise ValueError('ELF load segment is outside application RAM or malformed')
            if size:
                segments.append((physical - ram_base, data[off:off + size]))
        if not segments or min(off for off, _ in segments) != 0:
            raise ValueError('ELF has no application header at RAM origin')
        # Several run addresses may share one load range. The wire image can
        # supply only one value for each byte in that range.
        image = bytearray()
        for off, part in sorted(segments, key=lambda segment: segment[0]):
            overlap = min(len(part), max(0, len(image) - off))
            if image[off:off + overlap] != part[:overlap]:
                raise ValueError('ELF load segments disagree on overlapping bytes')
            if off > len(image):
                image.extend(bytes(off - len(image)))
            image.extend(part[overlap:])
        data = bytes(image)
    if not 0 < len(data) <= capacity:
        raise ValueError(f'Image must contain 1..{capacity} bytes, preserving loader stack')
    validate_application(data, ram_base, capacity, entry=entry)
    return data


def validate_application(data, ram_base, capacity, *, entry=None):
    """Check the prism_ram_app_v4 header (boot/image.h) against the RAM window.

    The nine words hold magic, image_end, bss_start, bss_end, stack_bottom,
    entry, timer and software handler addresses, and the external dispatcher
    address. Code pointers must be halfword-aligned and inside the image after
    the header. An ELF entry must equal the header entry.
    """
    header = struct.Struct('<9I')
    if len(data) < header.size:
        raise ValueError('Missing prism_ram_app_v4 application header; rebuild firmware with a matching SDK')
    magic, end, bss_start, bss_end, stack_bottom, main, *handlers = header.unpack_from(data)
    limit = ram_base + capacity
    code_start = ram_base + header.size
    if magic != int.from_bytes(b'PRM4', 'little'):
        raise ValueError('Invalid prism_ram_app_v4 application header magic; rebuild firmware with a matching SDK')
    if (end != ram_base + len(data) or end & 3 or
            not end <= bss_start <= bss_end <= limit or (bss_start | bss_end) & 3 or
            stack_bottom != limit or main & 1 or not code_start <= main < end or
            any(p & 1 or not code_start <= p < end for p in handlers) or
            (entry is not None and entry != main)):
        raise ValueError('Invalid prism_ram_app_v4 header, application RAM bounds or entry')


class UARTReadTimeout(TimeoutError):
    """Retain partial response bytes when a transport read misses its deadline."""

    def __init__(self, received):
        super().__init__("UART loader timed out; press the board's reset button to re-enter the boot service")
        self.received = received


def received_dump(data):
    ascii_text = ''.join(chr(byte) if 32 <= byte < 127 else '.' for byte in data)
    return f'received {len(data)} bytes: hex=[{data.hex(" ")}] ASCII=[{ascii_text}]'


class SerialPort:
    """Portable 8N1 transport with per-operation deadlines and no flow control.

    Opening a port is not a CPU-reset operation. RTS/DTR are deasserted before
    opening where the host driver permits it; the board still requires manual
    reset to enter its boot service.
    """

    def __init__(self, path, baud):
        try:
            import serial
        except ImportError as error:
            raise ValueError('PySerial is required for UART upload; install it with '
                             f'"{sys.executable}" -m pip install pyserial, or use PlatformIO') from error
        self._serial_module = serial
        self.connection = serial.serial_for_url(
            path, baudrate=baud, bytesize=serial.EIGHTBITS, parity=serial.PARITY_NONE,
            stopbits=serial.STOPBITS_ONE, timeout=0, write_timeout=0,
            xonxoff=False, rtscts=False, dsrdtr=False, do_not_open=True)
        try:
            self.connection.rts = False
            self.connection.dtr = False
            self.connection.open()
            self.connection.reset_input_buffer()
            self.connection.reset_output_buffer()
        except BaseException:
            self.connection.close()
            raise

    def close(self):
        self.connection.close()

    def read_exact(self, size, timeout):
        result = bytearray()
        deadline = time.monotonic() + timeout
        while len(result) < size:
            left = deadline - time.monotonic()
            if left <= 0:
                raise UARTReadTimeout(bytes(result))
            self.connection.timeout = left
            result.extend(self.connection.read(size - len(result)))
        return bytes(result)

    def read_some(self, size=4096, timeout=1):
        # Wait for one byte, then consume what is already buffered rather than
        # waiting for a full monitor-sized block on hosts without select(fd).
        self.connection.timeout = timeout
        first = self.connection.read(1)
        if not first or size <= 1:
            return first
        pending = min(self.connection.in_waiting, size - 1)
        return first + (self.connection.read(pending) if pending else b'')

    def write(self, data, timeout):
        data = memoryview(data)
        deadline = time.monotonic() + timeout
        while data:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError('UART write timed out')
            self.connection.write_timeout = left
            try:
                count = self.connection.write(data)
            except self._serial_module.SerialTimeoutException as error:
                raise TimeoutError('UART write timed out') from error
            data = data[count:]


def upload(port, image, timeout=15, *, baud=BOOT_SERVICE_BAUD):
    """Run the direct boot-service exchange: PRSM/PBL3, length and CRC32 header/H, image/K.

    A K failure byte is C (CRC mismatch), E (receive timeout or error) or L
    (invalid application header). Each operation has its own timeout. The
    payload write also allows its 8N1 transmission time, and so does the wait
    for the K, because the loader checks the CRC after the last byte.
    """
    check_timeout(timeout)
    transfer = len(image) * 10 / baud
    port.write(b'PRSM', timeout)
    # Stray bytes can precede PBL3: output that the USB-UART adapter received
    # before the boot service started, such as an earlier application's last line.
    # The boot service skips stray bytes before PRSM in the same way.
    response = b''
    deadline = time.monotonic() + timeout
    try:
        response = port.read_exact(4, timeout)
        while not response.endswith(b'PBL3') and len(response) < 64:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise UARTReadTimeout(b'')
            response += port.read_exact(1, remaining)
    except TimeoutError as error:
        raise TimeoutError(f'Synchronization failed waiting for PBL3 after PRSM: '
                           f'{received_dump(response + getattr(error, "received", b""))}; {error}') from error
    if not response.endswith(b'PBL3'):
        raise ValueError(f'Synchronization failed waiting for PBL3 after PRSM: '
                         f'{received_dump(response)}; reset the CPU and retry')
    port.write(struct.pack('<II', len(image), zlib.crc32(image)), timeout)
    status = port.read_exact(1, timeout)
    if status != b'H':
        raise ValueError(f'Loader rejected header: {status!r}')
    port.write(image, timeout + transfer)
    status = port.read_exact(1, timeout + transfer)
    if status != b'K':
        raise ValueError(f'Upload rejected: {status!r} (C=CRC, E=receive timeout/error, L=invalid application header)')


def load_bridge_targets(path, instances=None, *, reader=None):
    """Validate descriptors and physical endpoint agreement before opening the shared port."""
    try:
        return _load_bridge_targets(path, instances, reader=reader)
    except (KeyError, TypeError, AttributeError) as error:
        raise ValueError('Malformed UART bridge target descriptor') from error


def _load_bridge_targets(path, instances=None, *, reader=None):
    if reader is None:
        from scripts.build.system_boot import upload_target
        reader = upload_target
    path = Path(path)
    declaration = json.loads(path.read_text())
    schema = declaration.get('schema')
    if schema == 'prism_uart_bridge_target_v1':
        paths = declaration.get('targets', {})
        if not isinstance(paths, dict) or not paths or type(declaration.get('protocol')) is not int or declaration['protocol'] != 1:
            raise ValueError('Invalid UART bridge group descriptor')
        names = tuple(paths)
        selected = tuple(name.strip() for name in instances.split(',')) if instances is not None else names
        if not selected or len(set(selected)) != len(selected) or any(name not in paths for name in selected):
            raise ValueError('--instances must list unique instance names from the UART bridge group')
        targets = {name: reader(Path(paths[name]) if Path(paths[name]).is_absolute() else path.parent / paths[name])
                   for name in selected}
        bridge_name = declaration.get('name')
        baud = declaration.get('baud')
    elif schema == 'prism_system_uart_target_v1':
        target = reader(path)
        bridge = target.get('uart', {}).get('bridge')
        if not isinstance(bridge, dict):
            raise ValueError('The selected target does not use a UART bridge')
        names = tuple(bridge.get('targets', ()))
        selected = (target.get('instance'),)
        if instances is not None and tuple(name.strip() for name in instances.split(',')) != selected:
            raise ValueError('A per-instance target selects only its own UART bridge instance')
        targets = {selected[0]: target}
        bridge_name = bridge.get('name')
        baud = target.get('loader', {}).get('baud')
    else:
        raise ValueError('Expected a generated UART bridge group or per-instance target')
    if not 1 <= len(names) <= 32 or len(set(names)) != len(names) or any(not isinstance(name, str) or not name for name in names):
        raise ValueError('UART bridge descriptor requires 1..32 unique target names')
    if not isinstance(bridge_name, str) or not bridge_name or type(baud) is not int or baud != BOOT_SERVICE_BAUD:
        raise ValueError('Unsupported UART bridge name or baud')
    endpoints = []
    mask = 0
    for name, target in targets.items():
        bridge = target.get('uart', {}).get('bridge', {})
        if (target.get('instance') != name or name not in names or
                any(type(bridge.get(key)) is not int for key in ('index', 'version', 'max_payload')) or bridge != {
                'name': bridge_name, 'index': names.index(name), 'targets': list(names),
                'max_payload': 64, 'version': 1}):
            raise ValueError(f'{name}: inconsistent UART bridge instance metadata')
        target_baud = target.get('loader', {}).get('baud')
        if type(target_baud) is not int or target_baud != baud:
            raise ValueError(f'{name}: UART bridge and loader baud disagree')
        uart = target['uart']
        endpoint = []
        for pin in ('rx', 'tx'):
            route = uart[pin]
            if (not isinstance(route.get('resource'), str) or not route['resource'] or
                    not isinstance(route.get('port'), str) or not route['port'] or
                    type(route.get('bit')) is not int or route['bit'] < 0 or
                    type(route.get('width')) is not int or route['width'] != 1):
                raise ValueError(f'{name}: malformed UART bridge physical {pin} endpoint')
            endpoint.append(tuple(route[key] for key in ('resource', 'bit', 'width', 'port')))
        endpoints.append(tuple(endpoint))
        mask |= 1 << names.index(name)
    if any(endpoint != endpoints[0] for endpoint in endpoints[1:]):
        raise ValueError('Selected targets do not share one physical UART bridge endpoint')
    return {'names': names, 'selected': targets, 'mask': mask, 'baud': baud}


def _monitor_bridge(session):
    # Preserve per-source lines even when bridge events split them into bytes;
    # a line with no newline is flushed after 256 bytes.
    lines = {name: bytearray() for name in session.targets}
    try:
        while True:
            try:
                output = session.read_output()
            except TimeoutError:
                continue
            for name, data in output:
                pending = lines[name]
                pending.extend(data)
                while b'\n' in pending or len(pending) >= 256:
                    end = pending.index(10) + 1 if b'\n' in pending else 256
                    sys.stdout.buffer.write(f'[{name}] '.encode() + pending[:end])
                    if pending[end - 1] != 10:
                        sys.stdout.buffer.write(b'\n')
                    del pending[:end]
                    sys.stdout.buffer.flush()
    finally:
        for name, pending in lines.items():
            if pending:
                sys.stdout.buffer.write(f'[{name}] '.encode() + pending + b'\n')
        sys.stdout.buffer.flush()


def check_target_baud(requested, baud, path):
    if requested is not None and requested != baud:
        raise ValueError(f'Requested host baud {requested} does not match the boot service baud {baud} '
                         f'from {path}; remove --baud or pass --baud {baud}')


def _target_image(path, target):
    """Return the validated bytes and the RAM allocation used to link them."""
    from scripts.software_target import target_hart_count
    ram = target['memory_map']['storage']['ram']
    harts = target_hart_count(target)
    stack = target['runtime']['stack_bytes']
    image = load_image(path, ram['base'], ram['bytes'] - harts * stack)
    return image, (ram['base'], ram['bytes'], harts, stack)


def _run_bridge(args):
    from scripts.uart_bridge import BridgeSession
    selected = load_bridge_targets(args.target, args.instances)
    check_target_baud(args.baud, selected['baud'], args.target)
    image = None
    if not args.restart:
        allocation = None
        for name, target in selected['selected'].items():
            candidate, layout = _target_image(args.image, target)
            # The image header records only the bottom of the combined stacks.
            if allocation is not None and layout != allocation:
                raise ValueError(f'{name}: a common image requires the same RAM range, hart count '
                                 'and stack bytes per hart. Upload to each instance separately')
            if image is not None and candidate != image:
                raise ValueError(f'{name}: selected targets do not accept the same image bytes')
            image = candidate
            allocation = layout
    names = ', '.join(selected['selected'])
    with contextlib.closing(SerialPort(args.port, selected['baud'])) as port:
        session = BridgeSession(port, selected['names'], args.timeout)
        if args.restart:
            session.restart(selected['mask'])
            print(f'Restarted applications: {names}.', flush=True)
        else:
            session.upload(selected['mask'], image)
            print(f'Uploaded {len(image)} bytes once to {names}; all loaders accepted received-byte CRC; applications are starting.', flush=True)
        if args.monitor:
            with contextlib.suppress(KeyboardInterrupt):
                _monitor_bridge(session)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--port', required=True, help='USB-UART device, e.g. /dev/serial/by-id/...')
    p.add_argument('--image', type=Path, help='ELF/binary; required unless --restart is selected')
    selection = p.add_mutually_exclusive_group(required=True)
    selection.add_argument('--software-target', type=Path, help='standalone ISA/map/runtime software-target.json')
    selection.add_argument('--target', type=Path, help='generated per-instance or UART bridge group target JSON')
    p.add_argument('--baud', type=int,
                   help=f'must match the boot service; default from target or {BOOT_SERVICE_BAUD}')
    p.add_argument('--timeout', type=float, default=15)
    p.add_argument('--instances', help='comma-separated bridge instances; group target defaults to all')
    p.add_argument('--restart', action='store_true', help='restart retained applications through a UART bridge')
    p.add_argument('--monitor', action='store_true', help='display application UART output after upload')
    try:
        a = p.parse_args()
        check_timeout(a.timeout)
        if a.restart and a.image:
            raise ValueError('--restart uses the retained application; remove --image')
        if not a.restart and a.image is None:
            raise ValueError('--image is required unless --restart is selected')
        if a.target and (ROOT / 'scripts/build/layout.py').is_file():
            descriptor = json.loads(a.target.read_text())
            if not isinstance(descriptor, dict) or not isinstance(descriptor.get('uart', {}), dict):
                raise ValueError('Malformed generated UART target descriptor')
            if descriptor.get('schema') == 'prism_uart_bridge_target_v1' or descriptor.get('uart', {}).get('bridge'):
                _run_bridge(a)
                return
        if a.restart or a.instances is not None:
            raise ValueError('--restart and --instances require a generated UART bridge --target')
        if a.software_target:
            if a.baud is not None and a.baud != BOOT_SERVICE_BAUD:
                raise ValueError(f'Requested host baud {a.baud}; Prism boot services listen at {BOOT_SERVICE_BAUD} baud '
                                 '(set when the boot ROM is built; it cannot be changed from the application). '
                                 f'Set upload_speed = {BOOT_SERVICE_BAUD} in platformio.ini, or drop --baud')
            from scripts.software_target import read_target
            target = read_target(a.software_target)
            a.baud = BOOT_SERVICE_BAUD
        else:
            if not (ROOT / 'scripts/build/layout.py').is_file():
                raise ValueError('Hardware-aware --target validation requires a Prism checkout; '
                                 'use --software-target with this packaged uploader')
            from scripts.build.system_boot import upload_target
            target = upload_target(a.target)
            check_target_baud(a.baud, target['loader']['baud'], a.target)
            a.baud = target['loader']['baud']
        image, _ = _target_image(a.image, target)
        print("Press the board's reset button before upload to enter the boot service. FPGA configuration is unchanged.", flush=True)
        with contextlib.closing(SerialPort(a.port, a.baud)) as port:
            upload(port, image, a.timeout, baud=a.baud)
            print(f'Uploaded and CRC-verified {len(image)} bytes; application is starting.', flush=True)
            if a.monitor:
                with contextlib.suppress(KeyboardInterrupt):
                    while True:
                        data = port.read_some()
                        if data:
                            sys.stdout.buffer.write(data)
                            sys.stdout.buffer.flush()
    except KeyboardInterrupt:
        p.exit(130, 'Upload interrupted\n')
    except (OSError, ValueError, TimeoutError) as error:
        p.exit(1, f'{error}\n')


if __name__ == '__main__':
    main()
