"""Export firmware contracts from a resolved SoC and software runtime/service TOML.

Called by Layout, firmware and system_boot. Produces target descriptions and
runtime allocation files; rejects unavailable ISA profiles, invalid stacks,
missing sources and incompatible boot-service interfaces or execution contracts."""
import json
import hashlib
from datetime import date, datetime, time
from pathlib import Path
from scripts.build import isa, manifests
from scripts.build.components import rtl_identifier

ROOT = Path(__file__).resolve().parents[2]


def runtime_profile(layout, path=None):
    """Resolve runtime sources and require an aligned protected stack within installed RAM."""
    path = Path(path).resolve() if path else ROOT / 'boot/runtime.toml'
    profile = manifests.load(path, manifests.RUNTIME)
    stack = profile['stack_bytes']
    count = layout.config.get('num_tiles', 1)
    if (type(stack) is not int or not 512 <= stack or stack % 16 or
            stack * count >= layout.memory['ram_bytes']):
        raise ValueError('Runtime stack_bytes must be a multiple of 16, at least 512 and smaller than RAM')
    if profile.get('emulated_extensions'):
        raise ValueError('No implemented instruction-emulation runtime is provided by this exporter')
    for hart, capabilities in enumerate(hart_capabilities(layout)):
        missing = set(profile['required_native_extensions']) - set(capabilities['native_extensions'])
        if missing:
            raise ValueError(f'Runtime requires native extensions that hart {hart} lacks: ' + ', '.join(sorted(missing)))
    if profile.get('application_abi') != 'prism_ram_app_v4' or 'startup' in profile:
        raise ValueError('Runtime must use prism_ram_app_v4 with ROM startup')
    for key in ('linker',):
        source = (path.parent / profile[key]).resolve()
        if not source.is_file():
            raise ValueError(f'Missing runtime {key}: {source}')
        profile[key] = str(source)
    for key, files in manifests.runtime_files(path, profile).items():
        profile[key] = [str(source) for source in files]
    return {**profile, 'profile': str(path)}


def service_uart(layout, service=None):
    """Find the installed register bank the boot service addresses."""
    if service is None:
        service = getattr(layout, 'boot_service_config', {})
    contract = service.get('required_interfaces', {}).get('uart_registers')
    region = service.get('uart', {}).get('region')
    if not contract or not isinstance(region, str):
        return None
    base = layout.memory['mmio']['regions'].get(region, {}).get('base')
    return next((device for device in layout.peripherals if device['base'] == base and
                 device['data'].get('interfaces', {}).get('software') == contract), None)


def boot_service(layout, path=None):
    """Require the UART ABI and validated RAM execution contract for every hart.

    path defaults to the SoC manifest's boot_service; a SoC with
    boot_service = false has no boot service to validate.
    """
    if path is None:
        if layout.boot_service is None:
            raise ValueError(f'{layout.config_path}: boot_service = false; this action needs a SoC '
                             'with a boot service')
        path = layout.boot_service
    path = Path(path).resolve()
    service = manifests.load(path, manifests.SERVICE)
    # Every hart runs the boot service from the shared reset vector.
    tiles = layout.tiles if getattr(layout, 'multitile', False) else [layout]
    for tile in tiles:
        capabilities = tile.core['capabilities']
        missing = set(service['required_native_extensions']) - set(capabilities['native_extensions'])
        if missing:
            raise ValueError(f'{tile.core_path}: boot service requires unavailable native extensions: ' +
                             ', '.join(sorted(missing)))
        if capabilities.get('mmio') != 'implemented':
            raise ValueError(f'{tile.core_path}: the boot service reaches its UART through MMIO and needs '
                             'capabilities.mmio = "implemented"; set boot_service = false in the SoC '
                             'manifest for a core without MMIO')
        contracts = capabilities.get('validated_execution_contracts', [])
        string_list(contracts, f'{tile.core_path}: capabilities.validated_execution_contracts')
        if service['required_execution_contract'] not in contracts:
            raise ValueError(f'{tile.core_path}: boot service requires the validated RAM code-loading '
                             'execution contract; this tile has not established it')
    interfaces = service.get('required_interfaces', {})
    for name, interface in interfaces.items():
        if not isinstance(interface, str) or not interface:
            raise ValueError(f'{path}: required_interfaces.{name} must be a nonempty interface ID string')
        if layout.assembly.get('interfaces', {}).get(name) != interface:
            raise ValueError(f'Boot service requires interface {name}={interface}')
    uart = service.get('uart', {})
    region = uart.get('region')
    size = uart.get('register_bytes')
    if (not all(rtl_identifier(uart.get(key)) for key in ('region', 'rx', 'tx')) or
            type(size) is not int or size <= 0 or not interfaces.get('uart_registers')):
        raise ValueError(f'{path}: boot service requires UART region, RX and TX ports, '
                         'register_bytes and required_interfaces.uart_registers')
    contract = interfaces['uart_registers']
    device = service_uart(layout, service)
    if device is None and not any(d['data'].get('interfaces', {}).get('software') == contract
                                  for d in layout.peripherals):
        raise ValueError(f'Boot service requires interface uart_registers={contract}')
    pins = {'rx': ('input', uart['rx']), 'tx': ('output', uart['tx'])}
    if device is None or device['bytes'] < size or any(
            direction != device['data'].get('ports', {}).get(pin, {}).get('direction') or
            device['data']['ports'][pin].get('width') != 1 or pin not in device['connections']
            for direction, pin in pins.values()):
        raise ValueError(f'{path}: boot service requires a {contract} register bank with one-bit RX and TX '
                         f'at the {region} reservation base')
    service['logical_ports'] = {role: device['connections'][pin] for role, (_, pin) in pins.items()}
    service['uart_base'] = device['base']
    for key in ('startup', 'source', 'linker', 'runtime'):
        source = (path.parent / service[key]).resolve()
        if not source.is_file():
            raise ValueError(f'Missing boot service {key}: {source}')
        service[key] = str(source)
    service['sources'] = [str((path.parent / source).resolve()) for source in service.get('sources', [])]
    if any(not Path(source).is_file() for source in service['sources']):
        raise ValueError('Missing boot service source')
    headers = [(path.parent / header).resolve() for header in service.get('headers', [])]
    for header in headers:
        if not header.is_file():
            raise ValueError(f'Missing boot service header: {header}')
    service['headers'] = list(map(str, headers))
    if service.get('application_abi') != 'prism_ram_app_v4':
        raise ValueError('Boot service must declare prism_ram_app_v4')
    return {**service, 'manifest': str(path)}


def string_list(values, field):
    """Validate named lists used by the core's software contract."""
    if not isinstance(values, list) or any(not isinstance(value, str) or not value for value in values):
        raise ValueError(f'{field} must be a list of nonempty strings')
    if len(values) != len(set(values)):
        raise ValueError(f'{field} contains duplicate entries')


def validate_capabilities(capabilities, component_root, *, manifest=None):
    """Check core software-contract fields while preserving component metadata."""
    context = f'{manifest or component_root}: capabilities'
    required = ('status', 'xlen', 'native_extensions', 'compiler_march',
                'compiler_abi', 'evidence', 'limitations')
    missing = [key for key in required if key not in capabilities]
    if missing:
        raise ValueError(f'{context}: missing ' + ', '.join(missing))
    if capabilities['status'] not in ('implemented', 'partial'):
        raise ValueError(f'{context}.status must be "implemented" or "partial"')
    if type(capabilities['xlen']) is not int or capabilities['xlen'] != 32:
        raise ValueError(f'{context}.xlen must be the integer 32')
    for key in ('compiler_march', 'compiler_abi', 'mmio'):
        if key in capabilities and (not isinstance(capabilities[key], str) or not capabilities[key]):
            raise ValueError(f'{context}.{key} must be a nonempty string')
    for key in ('native_extensions', 'custom_extensions', 'evidence', 'limitations',
                'privilege_modes', 'interrupt_inputs', 'validated_execution_contracts'):
        if key in capabilities:
            string_list(capabilities[key], f'{context}.{key}')
    for key in ('instruction_access_faults', 'data_access_faults', 'benchmark_counters'):
        if key in capabilities and type(capabilities[key]) is not bool:
            raise ValueError(f'{context}.{key} must be a boolean')
    if not capabilities['evidence']:
        raise ValueError('Capability declarations require component-local source evidence')
    for filename in capabilities['evidence']:
        if not (component_root / filename).is_file():
            raise ValueError(f'Missing capability source evidence: {filename}')
    validate_compiler(capabilities, capabilities['compiler_march'], capabilities['compiler_abi'])


def validate_compiler(capabilities, march, abi=None):
    """Require a valid RV32 profile and ABI supported by the elaborated core."""
    requested = isa.parse(march)
    abi = isa.validate_abi(requested, abi)
    string_list(capabilities['native_extensions'], 'capabilities.native_extensions')
    native = isa.implied_extensions(capabilities['native_extensions'])
    missing = set(requested) - set(native)
    if missing:
        raise ValueError('Profile requires unavailable native extensions: ' + ', '.join(sorted(missing)) +
                         '; no instruction-emulation runtime is supplied by this target export')
    return {'march': march, 'abi': abi}


def hart_capabilities(layout):
    """Each hart's core capabilities, in mhartid order."""
    if getattr(layout, 'multitile', False):
        return [tile.core['capabilities'] for tile in layout.tiles]
    return [layout.core['capabilities']] * layout.config.get('num_tiles', 1)


def hart_profiles(layout):
    """Each hart's core, compiler march, MISA value and native extensions, in mhartid order."""
    tiles = layout.tiles if getattr(layout, 'multitile', False) else [layout] * layout.config.get('num_tiles', 1)
    return [{'hart': hart, 'core': tile.core['name'],
             'march': tile.core['capabilities']['compiler_march'],
             'misa': (1 << 30) | tile.extensions,
             'native_extensions': list(tile.core['capabilities']['native_extensions'])}
            for hart, tile in enumerate(tiles)]


def json_metadata(value):
    """Preserve TOML metadata in JSON, spelling date/time values as ISO strings."""
    if isinstance(value, (date, datetime, time)):
        return value.isoformat()
    if isinstance(value, dict):
        return {key: json_metadata(child) for key, child in value.items()}
    if isinstance(value, list):
        return [json_metadata(child) for child in value]
    return value


def target_description(layout, *, march=None, abi=None, runtime=None):
    capabilities = layout.core['capabilities']
    profile = runtime_profile(layout, runtime)
    directory = layout.generated
    if runtime:
        digest = hashlib.sha256(Path(profile['profile']).read_bytes()).hexdigest()[:16]
        directory = directory / 'runtime-profiles' / digest
        directory.mkdir(parents=True, exist_ok=True)
    layout._write_generated(directory / 'runtime.ld',
                            '/* Generated software runtime allocation. */\n'
                            f"STACK_SIZE = {profile['stack_bytes']};\n")
    from scripts.software_target import harts_header
    harts = hart_profiles(layout)
    layout._write_generated(directory / 'prism_harts.h', harts_header(harts))
    compiler = validate_compiler(capabilities, march or capabilities['compiler_march'],
                                 abi or capabilities['compiler_abi'])
    description = {'schema_version': 1, 'soc': layout.name, 'hart_count': layout.config.get('num_tiles', 1),
            'tile': layout.tile['name'], 'core': layout.core['name'], 'isa': layout.isa, 'extensions': layout.extensions, 'interfaces': layout.core['interfaces'],
            'harts': harts,
            'hardware': json_metadata(capabilities), 'compiler': compiler,
            'capability_evidence': 'source review; no full ISA compliance certification',
            'runtime': profile,
            'execution': {'native_extensions': capabilities['native_extensions'],
                          'status': capabilities['status']},
            'reference_simulator_isa': capabilities['native_march'],
            'peripherals': [{'name': d['name'], 'component': d['data']['name'], 'base': d['base'], 'bytes': d['bytes'],
                             **({'interrupt': d['interrupt']} if d.get('interrupt') else {})} for d in layout.peripherals],
            'memory_map': json.loads((layout.generated / 'memory-map.json').read_text()),
            'artifacts': {'header': str(layout.generated / 'prism_memory_map.h'),
                          'harts_header': str(directory / 'prism_harts.h'),
                          'linker_regions': str(layout.generated / 'memory.ld'),
                          'runtime_linker': str(directory / 'runtime.ld')},
            'limitations': ['MMIO map entries describe reservations; the peripherals list identifies installed controllers.',
                            'Boot-service compatibility is separate and is not established by compiler ISA selection.',
                            'Runtime startup, section placement, libraries and compiler overrides belong to the firmware project.']}
    if getattr(layout, 'multitile', False):
        # Shared hardware keeps only the capabilities every slot reports, with the
        # common compiler profile; tiles has each slot's record.
        description['tiles'] = layout.tile_records
        description['cores'] = [tile.core['name'] for tile in layout.tiles]
        description['capability_evidence'] = 'source review across all tiles; per-slot hardware and cache capabilities are in tiles'
        description['limitations'] += [
            'All harts share a reset vector; only hart 0 enters main. Secondary harts run software_irq_handler on MSIP.',
            'Timer and external interrupt levels reach every hart; firmware controls their per-hart enables.']
    return description
