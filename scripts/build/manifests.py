"""Read TOML with closed framework records and component-owned namespaces.

Named entries use their declared record schema; descriptive capability values
are unrestricted TOML. Diagnostics identify the source path and full key path.
SoC, system and component manifests may name a parent with `extends`;
load_inherited() owns that merge.
"""
import math
import os
from pathlib import Path
import re
from threading import get_ident
import tomllib


def write_changed(path, content):
    """Write text or bytes only when they differ, replacing the file whole.

    A reader sees either the earlier file or the complete new one, and an
    unchanged file keeps its timestamp."""
    path.parent.mkdir(parents=True, exist_ok=True)
    data = content.encode() if isinstance(content, str) else content
    if not path.exists() or path.read_bytes() != data:
        temporary = path.with_name(f'.{path.name}.{os.getpid()}.{get_ident()}.tmp')
        try:
            temporary.write_bytes(data)
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)
    return path


def fields(names, **nested):
    return {**dict.fromkeys(names.split()), **nested}


class Named:
    """A table whose user-chosen names each contain the same record schema."""

    def __init__(self, record=None):
        self.record = record


class PathsOr:
    """A path, false or an array of paths, or else tables that satisfy schema."""

    def __init__(self, schema):
        self.schema = schema


ANY_VALUE = object()
PORT = fields('direction width idle asynchronous_input')
ENTRY = fields('top files dependencies interface boundary components constraints', integration=fields('defines'))
COMPONENT = fields('''name extends dependencies files include_dirs test_dirs verification retirement_stream
    unit_tests unit_full_sources lint_waivers test_tile test_soc test_tile_benches examples
    max_harts max_tiles register_bytes
    address_alignment base_parameter part family toolchain programmer openfpgaloader_cable architecture uarch isa serial_enable
    synthesis_component''',
    vendor=fields('submodule hdl file_list files include_dirs'),
    generator=fields('repository commit host inputs commands notices', outputs=Named(),
                     downloads=[fields('url sha256 unpack')]),
    microarchitecture=Named(),
    microarchitecture_options=Named(fields('range values type default')),
    mmio_requirements=fields('required_regions slot_bytes'),
    entrypoints=Named(ENTRY),
    memory_primitives=Named(),
    interfaces=Named(),
    integration=fields('defines data_cache_instance tile_array tile_count_parameter master_count_parameter'),
    tile_array=fields('supported cache_boundary'),
    tile_clock_crossing=fields('interfaces'),
    capabilities=Named(ANY_VALUE),
    ports=Named(PORT),
    component_slots=Named(fields('entrypoint interface_key interface define region instance')),
    reset_source=fields('interface request_port board_reset_port acknowledge_port exempt_port exempt_words_parameter exempt_mask_parameter'),
    interrupt=fields('interface port kind'),
    interrupt_controller=fields('interface sources_port output_port present_parameter hart_count_parameter software_port'),
    bus_master=fields('interface port'),
    dma_requests=Named(fields('interface port')),
    dma_controller=fields('interface requests_port present_parameter'),
    bench_roles=[fields('name', pins=Named())],
    registers=[fields('name offset access count', fields=Named(fields('lsb width')))],
    test_runners=[fields('script arguments requires system')],
    proof=fields('cycles tile stand_ins sby soc'),
    benchmark=fields('profile_prefix', parameters=Named()),
    covered_by=Named(),
    protocol=fields('version baud max_targets max_payload'),
    peripheral_clock=fields('min_hz max_hz'),
    exemptions=fields('ineligible_regions reservation_bytes prefix_words'),
    spi_timing=fields('clock_port return_port bidirectional_input bidirectional_output bidirectional_enable'),
    memory_controller=fields('input_hz user_hz capacity_bytes constraints init_files generate_ip ip_inputs exclusive_primitives'),
    pads=Named(fields('direction width')),
    adapter_pins=fields('pad_ports grounded_ports'),
    system_clock=fields('input_port reset_port reset_active input_hz vco_hz vco_range_hz input_divider '
                        'feedback_multiplier_range feedback_multiplier_step '
                        'max_generated_domains min_divider max_divider constraints primitive '
                        'buffer reset_release output_count inverted_output_count uncertainty_ns'),
    pin_buffers=fields('bidirectional output'),
    configuration_properties=Named(),
    resources=Named(fields('port width directions constraints adapter')))
# Path-valued component and platform keys; each stays relative to the manifest that declares it.
COMPONENT_PATHS = (
    'architecture', 'dependencies', 'files', 'include_dirs', 'test_dirs', 'examples', 'verification', 'uarch',
    'entrypoints.*.files', 'entrypoints.*.dependencies', 'entrypoints.*.constraints', 'test_runners.script',
    'test_runners.system', 'proof.tile', 'proof.stand_ins', 'proof.sby', 'proof.soc', 'test_tile', 'test_soc', 'vendor.submodule',
    'capabilities.evidence',
    'capabilities.private_unit_sources', 'system_clock.constraints', 'resources.*.constraints',
    'resources.*.adapter', 'synthesis_component', 'memory_controller.generate_ip', 'memory_controller.ip_inputs',
    'memory_controller.constraints', 'memory_controller.init_files')
CACHE_CHOICE = PathsOr(fields('component', settings=Named()))
SOC = fields('''name extends tile fabric num_tiles memory assembly files include_dirs test_dirs
    boot_service target_clock_mhz''',
    tiles=PathsOr([fields('count core isa', core_settings=Named(), instruction_cache=CACHE_CHOICE,
                          data_cache=CACHE_CHOICE)]),
    components=Named(),
    peripherals=Named(fields('component interrupt region offset', connections=Named(), dma_requests=Named())))
# A SoC that declares one of these keys drops the inherited alternatives: tiles
# describes every slot, and tile repeats one manifest num_tiles times.
SOC_ALTERNATIVES = {'tiles': ('tile', 'num_tiles'), 'tile': ('tiles',)}
# Path-valued SoC keys; '*' matches every entry of a named table.
SOC_PATHS = ('tile', 'tiles', 'tiles.core', 'tiles.instruction_cache', 'tiles.instruction_cache.component',
             'tiles.data_cache', 'tiles.data_cache.component', 'fabric', 'memory', 'assembly', 'boot_service',
             'files', 'include_dirs', 'test_dirs', 'components.*', 'peripherals.*.component')
SYSTEM = fields('name extends comparative',
    clocks=Named(),
    socs=Named(fields('manifest clock peripheral_clock tile_clocks', device_clocks=Named())),
    nets=Named(fields('direction width to from sample_clock')),
    uart_bridges=Named(fields('targets component')),
    board=fields('platform', pins=Named(fields('resource input output enable drive_low bit source_bit width')),
                 memory=fields('soc controller'),
                 adc=fields('resource peripheral'),
                 spi=Named(fields('min_divider input_delay_ns'))))
SYSTEM_PATHS = ('board.memory.controller', 'socs.*.manifest', 'uart_bridges.*.component')
TILE = fields('name core instruction_cache data_cache', capabilities=Named(ANY_VALUE))
MEMORY = fields('extends rom_base rom_bytes rom_reserved_bytes ram_base ram_bytes ram_reserved_bytes',
    interrupts=Named(),
    dma_requests=Named(),
    exempt=Named(fields('bit region offset')),
    mmio=fields('base bytes peripheral_stride', regions=Named(fields('base bytes registers status description'))))
CHECKS = fields('cache_boundary data_request_bits response_capture_registers stateless_controller')
RUNTIME = fields('name stack_bytes linker required_native_extensions emulated_extensions application_abi sources headers')
SERVICE = fields('name transport startup source sources headers linker runtime required_native_extensions required_execution_contract application_abi',
    required_interfaces=Named(),
    uart=fields('region rx tx register_bytes'))
BENCH_PROGRAM = fields('name source kind region parameter elf clock_hz peripheral_hz baud timeout_ms fill_word reference '
    'stress_seeds stress_length', defines=None, build=None, symbols=None, sources=None, exclude=None)
BENCH_WHEN = fields('peripherals regions ports interrupts coherent min_harts max_harts reset_source boot_service retirement_stream '
    'extensions absent_extensions dma_requests devices device_interrupts distinct_inputs exempt min_ram_bytes max_ram_bytes '
    'timer_irq service_irq tile_clocks',
    core_capabilities=Named(), data_cache_capabilities=Named())
BENCH_CASE = fields('name case image plusargs max_cycles max_instructions memory_latency timeout memory covers covers_interfaces',
    parameters=Named(), matrix=Named(ANY_VALUE),
    when=BENCH_WHEN, programs=[BENCH_PROGRAM])
BENCH = fields('name source top memory_latency case', parameters=Named(), cases=[BENCH_CASE], include=None,
    runner=fields('program default_assembly external_memory_cases accepts_latency finish_on_wfi gls_scope cache_dump helpers integration_suite optimize',
                  report=fields('required_text line_prefix title')))
# A file that a bench description's include names: shared case records only.
BENCH_CASES = fields('', cases=[BENCH_CASE])
TRAPS = fields('',
    exceptions=Named(), access_faults=Named(), interrupts=Named())


def validate(data, schema, path, prefix=''):
    """Check record keys and bench role values."""
    if schema is ANY_VALUE:
        return
    if isinstance(schema, PathsOr):
        if not isinstance(data, dict) and not (isinstance(data, list) and any(isinstance(item, dict) for item in data)):
            return
        schema = schema.schema
    if isinstance(schema, list):
        if not isinstance(data, list):
            raise ValueError(f'{path}: {prefix} must be an array of tables')
        for index, record in enumerate(data):
            validate(record, schema[0], path, f'{prefix}[{index}]')
        return
    if isinstance(schema, (dict, Named)):
        if not isinstance(data, dict):
            raise ValueError(f'{path}: {prefix or "manifest"} must be a table')
        if isinstance(schema, dict):
            unknown = data.keys() - schema.keys()
            if unknown:
                key = sorted(unknown)[0]
                full = f'{prefix}.{key}' if prefix else key
                raise ValueError(f'{path}: unknown key {full!r}; allowed keys: ' + ', '.join(sorted(schema)))
        for key, value in data.items():
            child = schema.record if isinstance(schema, Named) else schema[key]
            validate(value, child, path, f'{prefix}.{key}' if prefix else key)
        if schema is COMPONENT:
            names = set()
            for index, role in enumerate(data.get('bench_roles', [])):
                label = f'{path}: bench_roles[{index}]'
                name = role.get('name')
                if not isinstance(name, str) or not re.fullmatch(r'[a-z_][a-z0-9_]*', name) or name in names:
                    raise ValueError(f'{label}.name must be a unique lowercase identifier')
                names.add(name)
                if 'pins' not in role or any(not isinstance(signal, str) for signal in role['pins'].values()):
                    raise ValueError(f'{label}.pins must be a table of strings')
    elif isinstance(data, dict) or (isinstance(data, list) and any(isinstance(value, dict) for value in data)):
        raise ValueError(f'{path}: {prefix} must be a scalar or scalar array; allowed keys: none')


def memory_map(path):
    """Resolve register descriptions at the map that declares each region."""
    data = load(path, MEMORY)
    if 'extends' in data:
        return load_inherited(path, MEMORY, ('mmio.regions.*.registers',))
    return data, [Path(path)]


def runtime_files(path, profile):
    """Resolve the runtime files that share a directory with the exported target."""
    names = {'ram_start.S', 'linker.ld', 'memory.ld', 'runtime.ld', 'compiler.mk',
             'memory-map.json', 'software-target.json', 'riscv.h', 'unchecked.h',
             'prism_memory_map.h', 'prism_irq_handlers.h', 'prism_irq_dispatch.c',
             'prism_harts.h', 'prism_clocks.h'}
    files = {}
    for group in ('sources', 'headers'):
        entries = profile.get(group, [])
        if not isinstance(entries, list) or any(not isinstance(name, str) or not name for name in entries):
            raise ValueError(f'{path}: Runtime {group} must be a list of file paths')
        files[group] = []
        for name in entries:
            source = path.parent / name
            if source.name in names:
                raise ValueError(f'{path}: Runtime file name is reserved or duplicated: {source.name}')
            if not source.is_file():
                raise ValueError(f'{path}: Missing runtime source/header: {source}')
            names.add(source.name)
            # The descriptor and #include directives use the declared name of a symlink.
            files[group].append(source.parent.resolve() / source.name)
    return files


def read(path):
    try:
        return tomllib.loads(Path(path).read_text())
    except tomllib.TOMLDecodeError as error:
        raise ValueError(f'{path}: {error}') from error


def load(path, schema):
    path = Path(path)
    data = read(path)
    validate(data, schema, path)
    return data


def positive_number(value):
    """True for a finite positive TOML integer or float; booleans are not numbers."""
    return type(value) in (int, float) and math.isfinite(value) and value > 0


def _table(data, dotted):
    for key in dotted.split('.'):
        if not isinstance(data, dict):
            return None
        data = data.get(key)
    return data if isinstance(data, dict) else None


def _anchor(data, pattern, base):
    """Make the path-valued keys matching pattern absolute, relative to base."""
    head, _, rest = pattern.partition('.')
    for key in (list(data) if head == '*' else [head] if head in data else []):
        value = data[key]
        if rest:
            if isinstance(value, dict):
                _anchor(value, rest, base)
            elif isinstance(value, list):
                for record in value:
                    if isinstance(record, dict):
                        _anchor(record, rest, base)
        elif isinstance(value, str) and value:
            data[key] = str((base / value).resolve())
        elif isinstance(value, list):
            data[key] = [str((base / item).resolve()) if isinstance(item, str) and item else item
                         for item in value]


def _merge(base, override):
    result = dict(base)
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(result.get(key), dict):
            result[key] = _merge(result[key], value)
        else:
            result[key] = value
    return result


def load_inherited(path, schema, paths, removable=(), _chain=()):
    """Load path and its extends chain as one record; return (data, files parent first).

    Each file is validated before merging, so an unknown key cites the file that
    declares it. Keys listed in paths become absolute relative to the file that
    declares them. Tables merge by key; scalars and arrays replace. In a table
    named in removable, `<entry> = false` deletes the inherited entry. A SoC key
    in SOC_ALTERNATIVES also deletes the inherited keys it replaces, but over one
    inherited [[tiles]] block, tile keeps the block's count and num_tiles
    replaces only the count.
    """
    path = Path(path).resolve()
    if path in _chain:
        raise ValueError(f'{path}: extends cycle: ' + ' -> '.join(map(str, (*_chain, path))))
    data = read(path)
    # Separate removal markers from entries that must satisfy the table schema.
    removals = []
    for table in removable:
        entries = _table(data, table)
        for name, value in list((entries or {}).items()):
            if value is False:
                removals.append((table, name))
                del entries[name]
    validate(data, schema, path)
    # Anchor before merging so inherited paths keep the parent's directory.
    for pattern in paths:
        _anchor(data, pattern, path.parent)
    parent = data.pop('extends', None)
    if parent is None:
        if removals:
            table, name = removals[0]
            raise ValueError(f'{path}: {table}.{name} = false removes an inherited entry; add extends')
        return data, [path]
    if not isinstance(parent, str) or not parent:
        raise ValueError(f'{path}: extends must name a parent manifest path')
    parent_path = (path.parent / parent).resolve()
    if not parent_path.is_file():
        raise ValueError(f'{path}: extends names a missing manifest: {parent_path}')
    merged, files = load_inherited(parent_path, schema, paths, removable, (*_chain, path))
    for table, name in removals:
        entries = _table(merged, table)
        if entries is None or name not in entries:
            raise ValueError(f'{path}: {table}.{name} = false removes nothing; '
                             f'{parent_path} and its parents define no such entry')
        del entries[name]
    if schema is SOC:
        blocks = merged.get('tiles')
        if 'tiles' not in data and isinstance(blocks, list) and len(blocks) == 1 and isinstance(blocks[0], dict):
            if 'tile' in data:
                merged['num_tiles'] = blocks[0].get('count', 1)
            elif 'num_tiles' in data:
                if type(data['num_tiles']) is not int or data['num_tiles'] < 1:
                    raise ValueError(f'{path}: num_tiles must be a positive integer')
                merged['tiles'] = [{**blocks[0], 'count': data.pop('num_tiles')}]
        for key, replaced in SOC_ALTERNATIVES.items():
            if key in data:
                for name in replaced:
                    if name not in data:
                        merged.pop(name, None)
    return _merge(merged, data), [*files, path]
