"""Build UART boot services and export per-instance upload descriptors.

Called by SystemLayout with a board declaration and resolved SoCs. Validates
physical UART routes, service contracts and clocks before compiling ROM images.
upload_target() checks descriptor bounds and artifact hashes for the uploader."""
import hashlib
import json
import shutil
from pathlib import Path

from scripts.build.software import boot_service, target_description
from scripts.build.platforms import load_platform
from scripts.build.system_platform import bind_board, clock_hz
from scripts.firmware import build
from scripts.software_target import target_hart_count
ROOT = Path(__file__).resolve().parents[2]


def prepare(system, board):
    """Compile each boot service and write per-instance and per-bridge upload descriptors.

    Every SoC whose manifest names a boot_service gets
    generated/<soc>/boot-service/ (ROM image and build.json) and
    generated/<soc>/software-target.json; each bridge gets
    generated/<bridge>/bridge-target.json. Returns {soc: service record}, whose
    image SystemLayout uses as the SoC's boot ROM.
    """
    # Resolve all physical boundaries and service contracts before invoking GCC.
    platform, _, clocks, _, _, links, _, _ = bind_board(system, board)
    clock = load_platform(platform)[0]['system_clock']
    pending = {}
    for name in system.instances:
        bridge = system.uart_membership.get(name)
        target = system.layouts[name]
        if target.boot_service is None:
            continue
        service = boot_service(target)
        if service['transport'] != 'prism_uart_loader_v3':
            raise ValueError(f'{name}: unsupported boot-service transport')
        routes = {}
        for pin, port in service['logical_ports'].items():
            signal = system.connections.get((name, port))
            if bridge:
                spec = system.uart_bridges[bridge['name']]['spec']
                signal = spec.rx if pin == 'rx' else spec.tx
            if signal is None:
                raise ValueError(f'{name}: boot UART {pin} requires a logical I/O route')
            physical = [(assignment, resource, width) for assignment, resource, width in links
                        if (assignment.input if pin == 'rx' else assignment.output) == signal]
            if len(physical) != 1:
                raise ValueError(f'{name}: boot UART {pin} requires one physical endpoint')
            assignment, resource, width = physical[0]
            routes[pin] = {'resource': assignment.resource, 'bit': assignment.bit, 'width': width,
                           'logical': signal, 'port': resource['port']}
        pending[name] = (target, service, routes)
    # Protocol masks identify members within one bridge. Two independent
    # bridge decoders on the same physical RX would both execute those masks.
    # Preserve generic input fanout, but reject this ambiguous boot transport.
    for name, (_, _, routes) in pending.items():
        membership = system.uart_membership.get(name)
        if not membership:
            continue
        for other, (_, _, other_routes) in pending.items():
            if name != other and (routes['rx']['resource'], routes['rx']['bit']) == (other_routes['rx']['resource'], other_routes['rx']['bit']) and system.uart_membership.get(other, {}).get('name') != membership['name']:
                raise ValueError('Physical boot UART RX cannot feed different bridge/independent transports')
    result = {}
    for name, (target, service, routes) in pending.items():
        soc = system.instances[name]
        # Firmware uses the integer Hz floor of the realized clock; error is below 1 Hz.
        # The boot service runs on hart 0, so its CPU clock is hart 0's tile clock.
        cpu_hz = clock_hz(clock, clocks[system.tile_domains[name][0]])
        peripheral_hz = clock_hz(clock, clocks[soc.peripheral_clock])
        directory = system.generated / name / 'boot-service'
        metadata = build('loader', directory, clock_hz=cpu_hz, peripheral_hz=peripheral_hz,
                         service=service['manifest'], selected_layout=target)
        peers = [other for other, (_, _, other_routes) in pending.items()
                 if other != name and (other_routes['rx']['resource'], other_routes['rx']['bit']) ==
                                      (routes['rx']['resource'], routes['rx']['bit'])]
        software = target_description(target, runtime=service['runtime'])
        export_dir = system.generated / name
        for filename in ('compiler.mk', 'prism_memory_map.h', 'memory.ld', 'memory-map.json'):
            shutil.copyfile(target.generated / filename, export_dir / filename)
        shutil.copyfile(software['artifacts']['runtime_linker'], export_dir / 'runtime.ld')
        software['artifacts'] = {'header': str(export_dir / 'prism_memory_map.h'),
                                 'linker_regions': str(export_dir / 'memory.ld'),
                                 'runtime_linker': str(export_dir / 'runtime.ld')}
        software.update(schema='prism_system_uart_target_v1', instance=name,
                        loader={'directory': str(directory),
                                'metadata_sha256': hashlib.sha256((directory / 'build.json').read_bytes()).hexdigest(),
                                'image_sha256': metadata['image_sha256'],
                                'transport': service['transport'], 'baud': metadata['baud'],
                                'clock_hz': cpu_hz, 'peripheral_hz': peripheral_hz},
                        uart={**routes, 'rx_shared_with': [] if name in system.uart_membership else peers,
                              **({'bridge': system.uart_membership[name]} if name in system.uart_membership else {})})
        export = system.generated / name / 'software-target.json'
        export.write_text(json.dumps(software, indent=2) + '\n')
        result[name] = {'name': service['name'], 'manifest': service['manifest'],
                        'image': str(directory / 'boot_rom.mem'), 'image_sha256': metadata['image_sha256'],
                        'metadata': str(directory / 'build.json'), 'software_target': str(export)}
    for name, record in system.uart_bridges.items():
        bridge = record['spec']
        descriptor = {'schema': 'prism_uart_bridge_target_v1', 'name': name,
                      'protocol': record['protocol']['version'], 'baud': record['protocol']['baud'],
                      'targets': {target: result[target]['software_target'] for target in bridge.targets}}
        write = system.generated / name / 'bridge-target.json'
        write.parent.mkdir(parents=True, exist_ok=True)
        write.write_text(json.dumps(descriptor, indent=2) + '\n')
    return result


def upload_target(path):
    """Load a generated software-target.json for scripts/uart_upload.py.

    Reads files only. Rejects a target whose RX is shared with another boot
    service outside a bridge, whose ROM image or build.json hash changed, or
    whose build.json disagrees with the target's RAM, stack, ABI, baud or clocks.
    """
    try:
        return _validate_target(json.loads(Path(path).read_text()))
    except (KeyError, TypeError, AttributeError) as error:
        raise ValueError(f'Malformed system UART target descriptor: {path}') from error


def _validate_target(target):
    if target.get('schema') != 'prism_system_uart_target_v1':
        raise ValueError('Expected a generated system UART software target')
    if target.get('runtime', {}).get('application_abi') != 'prism_ram_app_v4':
        raise ValueError('Target requires prism_ram_app_v4; regenerate the system target and rebuild its ROM')
    loader = target['loader']
    directory = Path(loader['directory'])
    if loader['transport'] != 'prism_uart_loader_v3':
        raise ValueError('Unsupported UART service transport')
    bridge = target['uart'].get('bridge')
    if 'bridge' in target['uart'] and (
            not isinstance(bridge, dict) or
            any(type(bridge.get(key)) is not int for key in ('index', 'version', 'max_payload')) or
            bridge['version'] != 1 or bridge['max_payload'] != 64 or
            not isinstance(bridge.get('targets'), list) or
            not 0 <= bridge['index'] < len(bridge['targets']) or
            bridge['targets'][bridge['index']] != target['instance']):
        raise ValueError('Invalid UART bridge target metadata')
    if not isinstance(target['uart']['rx_shared_with'], list):
        raise ValueError('UART rx_shared_with must list the other receivers')
    if target['uart']['rx_shared_with']:
        raise ValueError('UART RX is broadcast to other boot services; independent upload requires independent RX routing')
    if hashlib.sha256((directory / 'build.json').read_bytes()).hexdigest() != loader['metadata_sha256'] or \
       hashlib.sha256((directory / 'boot_rom.mem').read_bytes()).hexdigest() != loader['image_sha256']:
        raise ValueError('Immutable service artifacts changed; regenerate the system target')
    metadata = json.loads((directory / 'build.json').read_text())
    ram = target['memory_map']['storage']['ram']
    if metadata.get('transport', 'prism_uart_loader_v3') != loader['transport']:
        raise ValueError('System target does not match its immutable service transport')
    expected = {'ram_base': ram['base'], 'ram_bytes': ram['bytes'],
                'hart_count': target_hart_count(target),
                'stack_bytes': target['runtime']['stack_bytes'],
                'application_abi': target['runtime']['application_abi'], 'baud': loader['baud'],
                'clock_hz': loader['clock_hz'], 'peripheral_hz': loader['peripheral_hz']}
    if any(type(metadata.get(key)) is not type(value) or metadata[key] != value for key, value in expected.items()):
        raise ValueError('System target does not match its immutable service map/runtime/clocks')
    return target
