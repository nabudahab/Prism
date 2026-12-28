"""Validate SoC component bindings and generate the peripheral assembly.

Called by Layout with the resolved SoC. configure() writes the memory map,
peripheral assembly and its bench-visible installed-device facts, then returns
the defines Layout appends to tile_selection.vh; it rejects incompatible interfaces,
register ranges, port connections, drivers, interrupt routes, DMA request routes
and bus masters the fabric cannot serve."""
from scripts.build import manifests
from scripts.build.components import IDENTIFIER, rtl_identifier
from scripts.build.memory import always_reset, dma_request_lines, interrupt_sources, exempt_words, generate
from scripts.build.registers import load as register_description

# Ports of prism_external_ram64_v1. Board controller adapters connect to these names.
EXTERNAL_RAM_PORTS = {
    'mem_n_rst': {'direction': 'output', 'width': 1},
    'mem_valid': {'direction': 'output', 'width': 1},
    'mem_write': {'direction': 'output', 'width': 1},
    'mem_address': {'direction': 'output', 'width': 32},
    'mem_byte_enable': {'direction': 'output', 'width': 8},
    'mem_write_data': {'direction': 'output', 'width': 64},
    'mem_complete': {'direction': 'input', 'width': 1},
    'mem_error': {'direction': 'input', 'width': 1},
    'mem_read_data': {'direction': 'input', 'width': 64},
}


def _peripheral_bindings(device, kind, pairs):
    """Each RTL name can be bound once. Several inputs may share a signal."""
    seen = set()
    result = []
    for name, value in pairs:
        if not rtl_identifier(name):
            raise ValueError(f"{device['name']}: invalid peripheral {kind} {name!r} in {device['path']}")
        if name in seen:
            raise ValueError(f"{device['name']}: duplicate peripheral {kind} {name!r} in {device['path']}")
        seen.add(name)
        result.append(f'.{name}({value})')
    return ', '.join(result)


def configure(layout):
    """Validate all component/device routes, then emit their decode, IRQ and pin wiring."""
    root = layout.config_root
    slots = layout.assembly['component_slots']
    selected = layout.config.get('components', {})
    if selected.keys() != slots.keys():
        raise ValueError('SoC components must select exactly: ' + ', '.join(slots))
    layout.soc_components = {}
    defines = ''
    for role, slot in slots.items():
        if not isinstance(selected[role], str) or not selected[role]:
            raise ValueError(f'{layout.config_path}: components.{role} must be a nonempty manifest path string')
        path = (root / selected[role]).resolve()
        data = layout.components.load(path)
        entry = layout.components.entry(path, slot['entrypoint'])
        accepted = slot['interface']
        if isinstance(accepted, str):
            accepted = [accepted]
        if data.get('interfaces', {}).get(slot['interface_key']) not in accepted:
            raise ValueError(f'{role}: incompatible component interface')
        layout.soc_components[role] = (path, slot['entrypoint'], data)
        defines += f"`define {slot['define']} {entry['top']}\n"
    storage_path, _, storage = layout.soc_components['ram']
    layout.external_memory = storage['interfaces']['memory'] == 'prism_external_ram64_v1'
    layout.memory_ports = storage.get('ports') if layout.external_memory else {}
    if layout.external_memory and layout.memory_ports != EXTERNAL_RAM_PORTS:
        raise ValueError(f'{storage_path}: prism_external_ram64_v1 requires exactly these [ports]: ' +
                         ', '.join(f"{name} ({port['direction']} {port['width']})"
                                   for name, port in EXTERNAL_RAM_PORTS.items()))
    declarations = []
    connections = []
    for name, port in layout.memory_ports.items():
        width = f"[{port['width'] - 1}:0] " if port['width'] > 1 else ''
        declarations.append(f"    {port['direction']} wire {width}{name},\n")
        connections.append(f'        .{name}({name}),\n')
    layout._write_generated(layout.generated / 'memory_ports.vh', ''.join(declarations))
    layout._write_generated(layout.generated / 'memory_connections.vh', ''.join(connections))
    if layout.external_memory:
        defines += '`define PRISM_EXTERNAL_MEMORY\n'
    component_paths = (layout.assembly_path, *(path for path, _, _ in layout.soc_components.values()))
    mmio_components = dict.fromkeys(dependency for component in component_paths
                                    for dependency in layout.components.closure(component))
    component_records = ((path, layout.components.records[path]) for path in mmio_components)
    _, layout.memory = generate(layout.root, {**layout.config, 'memory': str(layout.memory_path)},
                                layout.generated, components=component_records)
    layout.memory.update(backend=layout.soc_components['ram'][2]['name'],
                         bus=layout.soc_components['system_bus'][2]['name'])
    ports = {}
    reserved = {'clk', 'n_rst', 'peripheral_clk', 'peripheral_n_rst', 'test_port', 'halted',
                'dbg_addr', 'dbg_write', 'dbg_data_in', 'dbg_data_out', 'mmio', 'soft_irq', 'timer_irq', 'external_irq',
                'RESTART_APPLICATION', 'bus', 'external_bus', 'machine_timer_irq', 'machine_external_irq',
                'machine_software_irq', 'peripheral_software_irq', 'core_software_irq',
                'halt', 'devices', 'fabric', 'irq_sources', 'serial', 'CPU',
                'cpu_mmio', 'peripherals', 'ramif', 'physical_ramif', 'romif', 'rom_storageif',
                'peripheral_timer_irq', 'peripheral_external_irq', 'core_timer_irq', 'core_external_irq',
                'interrupt_crossing', 'same_clock_interrupts', 'peripheral_crossing', 'same_clock_peripherals',
                'RAM', 'ROM', 'RESTART_PC', 'RESTART_LUI', 'RESTART_JALR', 'restart_redirect_active',
                'application_restart', 'watchdog_application_restart', 'no_application_restart', 'direct_reset',
                'ENABLE_SERIAL', 'ENABLE_EXTERNAL', 'ENABLE_MMIO', 'ENABLE_APP_RESTART',
                'NUM_HARTS', 'RESET_PC', 'MEM_INIT_FILE', 'BOOT_ROM_INIT_FILE', 'RAM_LAT',
                'ASYNC_PERIPHERALS', 'masters', 'master_requests', 'master_ports', 'dma_requests',
                'NUM_MASTERS', 'MASTER_PORTS',
                'SEPARATE_BOARD_RESET', 'board_n_rst', 'cause_n_rst',
                'peripheral_input_n_rst', 'soc_reset_request', 'cpu_n_rst', 'device_n_rst', 'soc_reset', 'device_clk',
                'cpu_reset_allow', 'peripheral_reset_allow', 'watchdog_hold',
                'cpu_release', 'peripheral_release', 'exempt_snapshot', 'watchdog_exempt',
                'reset_active', 'reset_acknowledge', 'cpu_hold', 'fabric_n_rst', 'bus_n_rst',
                'ram_n_rst', 'rom_n_rst', 'reset_observed', 'reset_released', 'sequence_n_rst',
                'sequencer_n_rst', 'sequence_crossing', 'sequence_same_clock',
                'cpu_observed', 'cpu_released', 'tile_reset', 'fabric_reset', 'bus_reset',
                'ram_reset', 'rom_reset', 'transport_reset', 'PERIPHERAL_PORTS', 'EXEMPT_WORDS',
                'tile_clk', 'tile_n_rst', 'ASYNC_TILES', 'CPU_BLOCKS', 'hart_n_rst', 'tile_resets',
                'private_clk', 'private_n_rst', 'ASYNC_DEVICES', 'private_input_n_rst', 'MASTER_DEVICES',
                'tile_input_n_rst', 'hart_interrupts', 'hart_software_irq', 'hart_timer_irq',
                'hart_external_irq', 'restart_entry_fetched', 'restart_response_selected', 'restart_n_rst',
                # Locals of synthesis_top.sv, the other module that includes soc_ports.vh.
                'soc', 'system_bus'}
    instances = layout.config.get('peripherals', {})
    instance_reserved = {'bus', 'external_bus', 'machine_timer_irq', 'machine_external_irq',
                         'machine_software_irq', 'NUM_HARTS', 'masters', 'dma_requests',
                         'devices', 'fabric', 'irq_sources', 'ENABLE_SERIAL', 'ENABLE_EXTERNAL',
                         'board_n_rst', 'soc_reset_request', 'source_n_rst', 'reset_active', 'reset_acknowledge',
                         'exempt_snapshot', 'watchdog_exempt', 'reset_observed', 'reset_released',
                         'private_clk', 'private_n_rst', 'ASYNC_DEVICES'}
    reserved.update(layout.memory_ports)
    reserved.update(instance_reserved)
    generated_names = set()
    collisions = set()
    for name in instances:
        for suffix in ('_bus', '_reset', '_n_rst', '_observed', '_transport', '_clk', '_source_n_rst',
                       '_released', '_host', '_link', '_direct', '_irq_source', '_request_levels'):
            if name + suffix in generated_names | instance_reserved | instances.keys():
                collisions.add(name + suffix)
            generated_names.add(name + suffix)
    if collisions:
        raise ValueError('Generated peripheral reset/transport names collide: ' + ', '.join(sorted(collisions)) +
                         '. Rename a [peripherals.<name>] block')
    memory_collisions = layout.memory_ports.keys() & (generated_names | instances.keys())
    if memory_collisions:
        raise ValueError('Peripheral instance or generated names collide with external memory ports: ' +
                         ', '.join(sorted(memory_collisions)))
    reserved.update(generated_names)
    for name in instances:
        if not rtl_identifier(name) or name in instance_reserved:
            raise ValueError(f'{name!r}: peripheral instance names must be unreserved SystemVerilog identifiers')
    reserved.update(instances)
    devices, driven = [], set()
    exempt = layout.memory.get('exempt', {})
    words = exempt_words(layout.memory)
    for name, instance in instances.items():
        path = (root / instance['component']).resolve()
        data = layout.components.load(path)
        entry = layout.components.entry(path, 'peripheral')
        if data.get('interfaces', {}).get('mmio') != layout.soc_components['peripheral_bus'][2]['interfaces']['devices']:
            raise ValueError(f'{name}: incompatible peripheral bus interface')
        region_name = instance.get('region', name)
        if not isinstance(region_name, str) or region_name not in layout.memory['mmio']['regions']:
            raise ValueError(f'{name}: unknown MMIO region {region_name}')
        region = layout.memory['mmio']['regions'][region_name]
        offset = instance.get('offset', 0)
        size, alignment = data['register_bytes'], data['address_alignment']
        if 'reset_source' in data:
            size += 4 * (words - 1)
        for field, value in (('register_bytes', size), ('address_alignment', alignment)):
            if type(value) is not int or value <= 0:
                raise ValueError(f'{name}: {field} must be a positive integer')
        if 'registers' in data:
            register_description(path)
        if type(offset) is not int or offset < 0 or size <= 0 or offset + size > region['bytes']:
            raise ValueError(f'{name}: register range is outside its map reservation')
        base = region['base'] + offset
        if base % alignment:
            raise ValueError(f'{name}: address does not satisfy component alignment')
        if any(base < other['base'] + other['bytes'] and other['base'] < base + size for other in devices):
            raise ValueError(f'{name}: overlapping peripheral register ranges')
        if region.get('registers') is not None:
            description_path = layout.memory_path.parent / region['registers']
            description = register_description(description_path)
            expected = description['interfaces']['software']
            actual = data.get('interfaces', {}).get('software')
            if description_path.resolve() != path and actual != expected:
                raise ValueError(f'{name}: region {region_name} register description uses '
                                 f'{expected}, but installed component declares {actual!r}')
        connections = instance.get('connections', {})
        if connections.keys() != data.get('ports', {}).keys():
            raise ValueError(f'{name}: connect every declared peripheral port exactly once')
        for pin, signal in connections.items():
            declaration = {**data['ports'][pin]}
            if not rtl_identifier(signal) or signal in reserved:
                raise ValueError(f'{name}.{pin}: invalid or reserved SoC logical port {signal!r}')
            if (declaration.get('direction') not in ('input', 'output') or
                    type(declaration.get('width')) is not int or declaration['width'] < 1):
                raise ValueError(f'{path}: ports.{pin} requires input/output direction and positive width')
            declaration.setdefault('idle', 0)
            declaration.setdefault('asynchronous_input', False)
            if (type(declaration['idle']) is not int or not 0 <= declaration['idle'] < 1 << declaration['width'] or
                    type(declaration['asynchronous_input']) is not bool):
                raise ValueError(f'{path}: ports.{pin} requires an in-range idle value and boolean asynchronous_input')
            if declaration['direction'] == 'output':
                if signal in driven:
                    raise ValueError(f'{signal}: multiple peripheral drivers')
                driven.add(signal)
            if signal in ports and ports[signal] != declaration:
                raise ValueError(f'{name}.{pin}: incompatible SoC logical port {signal}')
            ports[signal] = declaration
        gate = data.get('serial_enable', False)
        if type(gate) is not bool:
            raise ValueError(f'{path}: serial_enable must be boolean')
        requests = instance.get('dma_requests', {})
        if not isinstance(requests, dict):
            raise ValueError(f'{name}: dma_requests must map request outputs to request names')
        kind = data.get('interrupt', {}).get('kind')
        default_route = 'timer' if kind == 'timer' else name if kind == 'external' else None
        route = instance.get('interrupt', default_route)
        if route is not None and route is not False and not isinstance(route, str):
            raise ValueError(f'{name}: interrupt must name a route or be false')
        devices.append(dict(name=name, path=path, data=data, top=entry['top'], base=base,
                            bytes=size, region=region_name, offset=offset, connections=connections,
                            gate=gate, interrupt=None if route is False else route, irq_bit=None,
                            dma_requests=requests))
    exempt_present = 0
    for device in devices:
        bindings = [(name, block) for name, block in exempt.items()
                    if layout.memory['mmio']['regions'][block['region']]['base'] + block.get('offset', 0) == device['base']]
        if bindings and always_reset(device['data']):
            raise ValueError(f"{device['name']}: exempt assignment targets an always-reset block")
        device['exempt_bit'] = bindings[0][1]['bit'] if bindings else None
        if bindings:
            exempt_present |= 1 << device['exempt_bit']
    if any('reset_source' in device['data'] for device in devices):
        for device in devices:
            if device['exempt_bit'] is None and not always_reset(device['data']):
                used_bits = {block['bit'] for block in exempt.values()}
                bit = next(bit for bit in range(len(used_bits) + 1) if bit not in used_bits)
                name = device['name'].lower().lstrip('_')
                if not name[:1].isalpha():
                    name = f'device_{name}'.rstrip('_')
                while name in exempt or name in ('word', 'mask', 'words'):
                    name += '_'
                region, offset = device['region'], device['offset']
                offset_field = f', offset = {offset:#x}' if offset else ''
                raise ValueError(
                    f"{device['name']}: installed eligible block in region {region!r} at offset {offset:#x} "
                    "needs a map exempt assignment. Add this line under [exempt]\n"
                    f'{name} = {{ bit = {bit}, region = "{region}"{offset_field} }}')
    irq_signals = {device['name'] + '_irq' for device in devices if device['interrupt'] is not None}
    request_signals = set()
    for device in devices:
        for output in device['data'].get('dma_requests', {}):
            signal = f"{device['name']}_{output}_request"
            if signal in request_signals:
                raise ValueError('Generated DMA request signal has multiple outputs: ' + signal)
            request_signals.add(signal)
    names = ports.keys() | instances.keys() | generated_names | instance_reserved
    collisions = (irq_signals | request_signals) & names | (irq_signals & request_signals)
    if collisions:
        raise ValueError('Generated peripheral IRQ or DMA request signals collide with names: ' +
                         ', '.join(sorted(collisions)))
    controllers = [d for d in devices if 'interrupt_controller' in d['data']]
    if len(controllers) > 1:
        raise ValueError('Current SoC assembly supports one external IRQ controller')
    for device in controllers:
        contract = device['data']['interrupt_controller']
        if (contract.get('interface') != 'prism_level_irq32_v1' or
                any(not IDENTIFIER.fullmatch(str(contract.get(key, '')))
                    for key in ('sources_port', 'output_port', 'present_parameter',
                                'hart_count_parameter', 'software_port'))):
            raise ValueError('IRQ controller requires explicit level32 interface and valid port/parameter names')
        limit = device['data'].get('max_harts')
        if type(limit) is not int or limit < 1:
            raise ValueError(f"{device['name']}: IRQ controller max_harts must be a positive integer")
        count = layout.config.get('num_tiles', 1)
        if count > limit:
            raise ValueError(f"{device['name']}: IRQ controller supports at most {limit} harts; requested {count}")
    source_bits = interrupt_sources(layout.memory)
    routed, timer_device = {}, None
    for device in devices:
        route = device['interrupt']
        if route is None:
            continue
        contract = device['data'].get('interrupt', {})
        if (contract.get('interface') != 'prism_level_irq_v1' or
                not IDENTIFIER.fullmatch(str(contract.get('port', '')))):
            raise ValueError(f"{device['name']}: component has no declared interrupt output")
        if contract.get('kind') == 'timer':
            if route != 'timer' or timer_device:
                raise ValueError('Connect at most one machine timer using interrupt = "timer"')
            timer_device = device
        elif contract.get('kind') == 'external':
            if not controllers or route not in source_bits or route in routed:
                raise ValueError(f"{device['name']}: external IRQ needs a controller and unique declared source")
            device['irq_bit'] = source_bits[route]
            routed[route] = device
        else:
            raise ValueError(f"{device['name']}: unsupported interrupt contract")
    # Each bound request output drives one numbered line; every DMA controller sees all lines.
    request_lines = dma_request_lines(layout.memory)
    dma_controllers = [d for d in devices if 'dma_controller' in d['data']]
    for device in dma_controllers:
        contract = device['data']['dma_controller']
        if (contract.get('interface') != 'prism_dma_request_v1' or
                any(not IDENTIFIER.fullmatch(str(contract.get(key, '')))
                    for key in ('requests_port', 'present_parameter'))):
            raise ValueError(f"{device['name']}: DMA controller requires the prism_dma_request_v1 interface "
                             'and valid port/parameter names')
    request_routes = {}
    for device in devices:
        declared = device['data'].get('dma_requests', {})
        for output, contract in declared.items():
            if (not IDENTIFIER.fullmatch(output) or contract.get('interface') != 'prism_dma_request_v1' or
                    not IDENTIFIER.fullmatch(str(contract.get('port', '')))):
                raise ValueError(f"{device['path']}: dma_requests.{output} requires the prism_dma_request_v1 "
                                 'interface and a valid port name')
        for output, line in device['dma_requests'].items():
            if output not in declared:
                raise ValueError(f"{device['name']}: component declares no DMA request output {output!r}")
            if line not in request_lines or line in request_routes:
                raise ValueError(f"{device['name']}.{output}: DMA request needs a unique line declared in the memory map")
            if not dma_controllers:
                raise ValueError(f"{device['name']}.{output}: DMA request needs an installed DMA controller")
            request_routes[line] = (device, output)
    # A bus master needs a fabric port; the fabric decides how its beats stay coherent.
    fabric = layout.components.load((root / layout.config['fabric']).resolve())
    # An array fabric with master ports snoops its tiles over the coherent array path. A
    # one-tile fabric receives its tile's coherence sideband and snoops that tile's data cache.
    array_fabric = fabric.get('integration', {}).get('tile_array') is True
    if (fabric.get('integration', {}).get('master_count_parameter') == 'NUM_MASTERS' and array_fabric and
            not fabric.get('interfaces', {}).get('coherent')):
        raise ValueError('A tile-array fabric with bus master ports must declare interfaces.coherent')
    masters = [d for d in devices if 'bus_master' in d['data']]
    if masters and not array_fabric:
        data_path, _, data_cache = getattr(layout, 'cache_components', {}).get('data', (None, None, {}))
        if not data_cache.get('interfaces', {}).get('coherent'):
            detail = f'{data_path} does not' if data_path is not None else f'{layout.tile_path} selects none'
            raise ValueError(f"{masters[0]['name']}: a bus master on one-tile fabric {fabric.get('name')} "
                             f'needs a data cache that declares interfaces.coherent; {detail}')
    for device in masters:
        contract = device['data']['bus_master']
        if not contract.get('interface') or not IDENTIFIER.fullmatch(str(contract.get('port', ''))):
            raise ValueError(f"{device['name']}: bus_master requires an interface and a valid port name")
        if (fabric.get('interfaces', {}).get('master') != contract['interface'] or
                fabric.get('integration', {}).get('master_count_parameter') != 'NUM_MASTERS'):
            raise ValueError(f"{device['name']}: fabric {fabric.get('name')} has no "
                             f"{contract['interface']} bus master port; select a fabric that declares "
                             'interfaces.master and integration.master_count_parameter')
    layout.peripherals = devices
    layout.bus_masters = [device['name'] for device in masters]
    reset_sources = []
    for device in devices:
        contract = device['data'].get('reset_source')
        if contract is None:
            continue
        request = contract.get('request_port')
        board_reset = contract.get('board_reset_port')
        port = device['data'].get('ports', {}).get(request, {})
        if (contract.get('interface') != 'prism_soc_reset_v2' or
                port.get('direction') != 'output' or port.get('width') != 1 or
                not rtl_identifier(board_reset) or board_reset in device['data'].get('ports', {}) or
                board_reset in ('bus', request, device['data'].get('interrupt', {}).get('port'))):
            raise ValueError(f"{device['name']}: invalid SoC reset-source contract")
        for key in ('acknowledge_port', 'exempt_port', 'exempt_words_parameter', 'exempt_mask_parameter'):
            if not rtl_identifier(contract.get(key)):
                raise ValueError(f"{device['name']}: reset source requires {key}")
        internal_ports = [board_reset, contract['acknowledge_port'], contract['exempt_port']]
        bound_ports = {'bus', device['data'].get('interrupt', {}).get('port'), *device['data'].get('ports', {})}
        if (len(set(internal_ports)) != len(internal_ports) or set(internal_ports) & bound_ports or
                contract['exempt_words_parameter'] == contract['exempt_mask_parameter']):
            raise ValueError(f"{device['name']}: invalid SoC reset-source contract")
        reset_sources.append(device['connections'][request])
    if len(reset_sources) > 1:
        raise ValueError('Current SoC assembly supports one watchdog reset source')
    layout.reset_sources = reset_sources
    defines += f'`define PRISM_HAS_RESET_SOURCE {int(bool(reset_sources))}\n'
    defines += f'`define PRISM_EXEMPT_WORDS {words}\n'
    defines += f'`define PRISM_PERIPHERAL_PORTS {max(1, len(devices))}\n'
    layout.peripherals = devices
    present = sum(1 << device['irq_bit'] for device in routed.values() if not device['gate'])
    serial_present = sum(1 << device['irq_bit'] for device in routed.values() if device['gate'])
    # Bench decode expectations use the same resolved ranges and serial gates
    # as the peripheral fabric; the map alone only reserves address space.
    abi_bits = max(8, *(8 * len(d['data'].get('interfaces', {}).get('software', '').encode())
                       for d in devices)) if devices else 8
    abi_values = ', '.join(f"{abi_bits}'h{int.from_bytes(d['data'].get('interfaces', {}).get('software', '').encode(), 'big'):x}"
                          for d in reversed(devices)) or "8'b0"
    metadata = ['// Installed-device arrays follow fabric order; ABI IDs are UTF-8 byte strings.',
                f'localparam int PERIPHERAL_COUNT = {len(devices)};',
                f'localparam int PERIPHERAL_TIMER_INDEX = {devices.index(timer_device) if timer_device else -1};',
                f"localparam logic [31:0] PERIPHERAL_IRQ_PRESENT = 32'h{present | serial_present:08x};",
                f"localparam logic [31:0] PERIPHERAL_GATED_IRQ_PRESENT = 32'h{present:08x};",
                f'localparam int PERIPHERAL_ABI_BITS = {abi_bits};',
                f"localparam logic [{max(1, len(devices)) - 1}:0][31:0] PERIPHERAL_BASES = "
                + '{' + (', '.join(f"32'h{d['base']:08x}" for d in reversed(devices)) or "32'b0") + '};',
                f"localparam logic [{max(1, len(devices)) - 1}:0][31:0] PERIPHERAL_BYTES = "
                + '{' + (', '.join(f"32'd{d['bytes']}" for d in reversed(devices)) or "32'b0") + '};',
                f"localparam logic [{max(1, len(devices)) - 1}:0] PERIPHERAL_SERIAL_GATED = "
                + '{' + (', '.join("1'b1" if d['gate'] else "1'b0" for d in reversed(devices)) or "1'b0") + '};',
                f'localparam logic [{max(1, len(devices)) - 1}:0][PERIPHERAL_ABI_BITS-1:0] PERIPHERAL_ABIS = '
                + '{' + abi_values + '};']
    regions = list(layout.memory['mmio']['regions'].values())
    metadata += [f'localparam int MMIO_REGION_COUNT = {len(regions)};',
                 f"localparam logic [{len(regions) - 1}:0][31:0] MMIO_REGION_BASES = " + '{' +
                 ', '.join(f"32'h{region['base']:08x}" for region in reversed(regions)) + '};',
                 f"localparam logic [{len(regions) - 1}:0][31:0] MMIO_REGION_BYTES = " + '{' +
                 ', '.join(f"32'd{region['bytes']}" for region in reversed(regions)) + '};']
    layout._write_generated(layout.generated / 'soc_peripheral_layout.vh', '\n'.join(metadata) + '\n')
    layout.assembly['peripheral_ports'] = ports
    emit_ports(layout, ports)
    # Export the installed UART ABI for assemblies that leave it to the device.
    layout.boot_service_config = {}
    if layout.boot_service is not None:
        service = manifests.load(layout.boot_service, manifests.SERVICE)
        layout.manifests.append(layout.boot_service)
        layout.boot_service_config = service
        contract = service.get('required_interfaces', {}).get('uart_registers')
        interfaces = layout.assembly['interfaces']
        if contract and any(d['data'].get('interfaces', {}).get('software') == contract for d in devices):
            interfaces.setdefault('uart_registers', contract)
    from scripts.build.bench_bindings import generate as bench_bindings
    bench_bindings(layout)
    # The assembly boundary carries the shared MMIO request and all declared logical pins.
    count = len(devices)
    lines = ['`include "mmio_if.vh"',
             'module soc_peripherals #(',
             f'    parameter int NUM_HARTS = {layout.config.get("num_tiles", 1)},',
             '    parameter bit ENABLE_SERIAL = 1,',
             '    parameter bit ENABLE_EXTERNAL = 0,',
             f"    parameter logic [{max(1, len(devices)) - 1}:0] ASYNC_DEVICES = '0",
             ') (',
             f'input wire [{max(1, len(devices)) - 1}:0] private_clk,',
             f'input wire [{max(1, len(devices)) - 1}:0] private_n_rst,',
             'mmio_if.device bus,', 'mmio_if.host external_bus,',
             f'mmio_if.host masters[{max(1, len(masters))}],',
             'output wire [NUM_HARTS-1:0] machine_software_irq,',
             'input wire board_n_rst,', 'input wire source_n_rst,',
             'input wire reset_active,', 'input wire reset_acknowledge,',
             f'input wire [{words - 1}:0][31:0] exempt_snapshot,',
             f'output wire [{words - 1}:0][31:0] watchdog_exempt,',
             f'output wire [{max(1, count) - 1}:0] reset_observed,',
             f'output wire [{max(1, count) - 1}:0] reset_released,',
             'output wire soc_reset_request,',
             'output wire machine_timer_irq,', 'output wire machine_external_irq' + (',' if ports else '')]
    declarations = []
    for signal, port in ports.items():
        width = f"[{port['width'] - 1}:0] " if port['width'] > 1 else ''
        declarations.append(f"{port['direction']} wire {width}{signal}")
    lines += [',\n'.join(declarations), ');', f'mmio_if devices[{max(1, count)}]();']
    for device in devices:
        if device['interrupt'] is not None:
            lines.append(f"wire {device['name']}_irq;")
            if device_clock_gap(device) is None:
                lines.append(f"wire {device['name']}_irq_source;")
        for output in device['data'].get('dma_requests', {}):
            lines.append(f"wire {device['name']}_{output}_request;")
    # Line 0 is the unpaced selection and unbound lines read low.
    request_present = sum(1 << request_lines[line] for line, (device, _) in request_routes.items()
                          if not device['gate'])
    request_serial_present = sum(1 << request_lines[line] for line, (device, _) in request_routes.items()
                                 if device['gate'])
    if dma_controllers:
        lines.append('wire [31:0] dma_requests;')
        by_number = {request_lines[line]: route for line, route in request_routes.items()}
        for number in range(32):
            level = "1'b0"
            if number in by_number:
                device, output = by_number[number]
                level = f"{device['name']}_{output}_request"
                if device['gate']:
                    level = f'ENABLE_SERIAL && {level}'
            lines.append(f'assign dma_requests[{number}] = {level};')
    if not masters:
        lines += ["    assign masters[0].clk = bus.clk;",
                  "    assign masters[0].n_rst = bus.n_rst;",
                  "    assign masters[0].valid = 1'b0;",
                  "    assign masters[0].write = 1'b0;",
                  "    assign masters[0].address = '0;",
                  "    assign masters[0].write_data = '0;",
                  "    assign masters[0].byte_enable = '0;"]
    lines.append("assign soc_reset_request = " + (' | '.join(reset_sources) or "1'b0") + ';')
    if not reset_sources:
        lines.append("assign watchdog_exempt = '0;")
    if not count:
        lines += ["assign reset_observed = '1;", "assign reset_released = '1;"]
    # Timer IRQ bypasses the external controller; routed external levels fill its 32-bit vector.
    timer_level = timer_device["name"] + "_irq" if timer_device else "1'b0"
    if timer_device and timer_device['gate']:
        timer_level = 'ENABLE_SERIAL && ' + timer_level
    lines.append(f"assign machine_timer_irq = {timer_level};")
    if not controllers:
        lines.append("assign machine_external_irq = 1'b0;")
        lines.append("assign machine_software_irq = '0;")
    if controllers:
        lines.append('wire [31:0] irq_sources;')
        by_bit = {device['irq_bit']: device for device in routed.values()}
        for bit in range(32):
            device = by_bit.get(bit)
            level = (device['name'] + '_irq') if device else "1'b0"
            if device and device['gate']:
                level = f'ENABLE_SERIAL && {level}'
            lines.append(f'assign irq_sources[{bit}] = {level};')
    # Packed base/size arrays follow bus device indices; serial gates remove decode ranges.
    bases = ', '.join(f"32'h{d['base']:08x}" for d in reversed(devices)) or "32'b0"
    sizes = ', '.join((f"(ENABLE_SERIAL ? 32'd{d['bytes']} : 32'd0)" if d['gate'] else f"32'd{d['bytes']}") for d in reversed(devices)) or "32'b0"
    top = layout.components.entry(layout.soc_components['peripheral_bus'][0], 'bus')['top']
    lines += [f"{top} #(.NUM_DEVICES({count}), .BASES({{{bases}}}), .SIZES({{{sizes}}}),",
              '.ENABLE_EXTERNAL(ENABLE_EXTERNAL)) fabric(.bus(bus), .downstream(devices), .external_bus(external_bus));']
    if not count:
        lines += ["    assign devices[0].ready=1;",
                  "    assign devices[0].error=1;",
                  "    assign devices[0].read_data=0;"]
    # Bind each peripheral bus, logical pins and optional IRQ/controller parameters.
    for index, device in enumerate(devices):
        name = device['name']
        params = []
        pins = [('bus', f'{name}_bus'), *device['connections'].items()]
        if 'base_parameter' in device['data']:
            params.append((device['data']['base_parameter'], f"32'h{device['base']:08x}"))
        if 'reset_source' in device['data']:
            contract = device['data']['reset_source']
            pins += [(contract['board_reset_port'], 'board_n_rst'),
                     (contract['acknowledge_port'], 'reset_acknowledge'),
                     (contract['exempt_port'], 'watchdog_exempt')]
            params += [(contract['exempt_words_parameter'], words),
                       (contract['exempt_mask_parameter'], f"{words * 32}'h{exempt_present:x}")]
        movable = device_clock_gap(device) is None
        if 'interrupt' in device['data']:
            signal = device['name'] + '_irq' if device['interrupt'] is not None else ''
            if signal and movable:
                signal += '_source'
            pins.append((device['data']['interrupt'].get('port'), signal))
        if 'interrupt_controller' in device['data']:
            contract = device['data']['interrupt_controller']
            params.append((contract['present_parameter'],
                           f"32'h{present:08x} | (ENABLE_SERIAL ? 32'h{serial_present:08x} : 32'b0)"))
            params.append((contract['hart_count_parameter'], 'NUM_HARTS'))
            pins += [(contract['sources_port'], 'irq_sources'),
                     (contract['output_port'], 'machine_external_irq'),
                     (contract['software_port'], 'machine_software_irq')]
        for output, contract in device['data'].get('dma_requests', {}).items():
            pins.append((contract['port'], f'{name}_{output}_request'))
        if 'dma_controller' in device['data']:
            contract = device['data']['dma_controller']
            params.append((contract['present_parameter'],
                           f"32'h{request_present:08x} | (ENABLE_SERIAL ? 32'h{request_serial_present:08x} : 32'b0)"))
            requests = f'{name}_request_levels' if movable else 'dma_requests'
            pins.append((contract['requests_port'], requests))
        if 'bus_master' in device['data']:
            pins.append((device['data']['bus_master']['port'], f'masters[{masters.index(device)}]'))
        parameters = ' #(' + _peripheral_bindings(device, 'parameter', params) + ')' if params else ''
        connections = _peripheral_bindings(device, 'port', pins)
        bit = device['exempt_bit']
        exempted = f'exempt_snapshot[{bit // 32}][{bit % 32}]' if bit is not None else "1'b0"
        lines += [f'mmio_if {name}_bus();', f'wire {name}_n_rst;', f'wire {name}_observed;']
        if movable:
            lines += private_clock_transport(device, index, exempted)
        else:
            lines += [f'soc_reset_leaf {name}_reset(.clk(bus.clk), .source_n_rst(source_n_rst),',
                      f'.board_n_rst(board_n_rst), .hold_reset(reset_active && !{exempted}),',
                      f'.n_rst({name}_n_rst), .observed({name}_observed), .released(reset_released[{index}]));',
                      f'assign reset_observed[{index}] = {exempted} || {name}_observed;',
                      f'mmio_exempt_adapter {name}_transport(.host(devices[{index}]),',
                      f'.device_n_rst({name}_n_rst), .device({name}_bus));']
        lines.append(f"{device['top']}{parameters} {name}({connections});")
    # Give unclaimed output ports deterministic idle levels.
    for signal, port in ports.items():
        if port['direction'] == 'output' and signal not in driven:
            lines.append(f"assign {signal} = {port.get('idle', 0)};")
    lines.append('endmodule\n')
    layout._write_generated(layout.generated / 'soc_peripherals.sv', '\n'.join(lines))
    # Internal MMIO exists when any device is ungated; with only gated devices it follows ENABLE_SERIAL.
    gate = "1'b1" if any(not d['gate'] for d in devices) else ('ENABLE_SERIAL' if devices else "1'b0")
    defines += f'`define PRISM_INTERNAL_MMIO_ENABLED ({gate})\n'
    # system.sv sizes its master ports from the count and connects them to a fabric that has them.
    defines += f'`define PRISM_NUM_MASTERS {len(masters)}\n'
    owners = ', '.join(f"32'd{devices.index(device)}" for device in reversed(masters)) or "32'd0"
    defines += f'`define PRISM_MASTER_DEVICES {{{owners}}}\n'
    if fabric.get('integration', {}).get('master_count_parameter') == 'NUM_MASTERS':
        defines += '`define PRISM_FABRIC_MASTERS\n'
    return defines


def device_clock_gap(device):
    """Return why a device must run on the peripheral clock, or None when it can have its own.

    The generated bank crosses a device's registers, interrupt level, received
    DMA request lines and master port. Every other connection of a device is
    synchronous to the peripheral clock.
    """
    data = device['data']
    if 'interrupt_controller' in data:
        return 'it is the interrupt controller'
    if 'reset_source' in data:
        return 'it is a reset source'
    if data.get('interrupt', {}).get('kind') == 'timer':
        return 'it is the machine timer, which counts the peripheral clock'
    if device['gate']:
        return 'its manifest sets serial_enable'
    if device['connections']:
        return 'it has SoC ports, which are synchronous to the peripheral clock'
    if device['dma_requests']:
        return 'its DMA request lines are synchronous to the peripheral clock'
    return None


def private_clock_transport(device, index, exempted):
    """Bank lines that let ASYNC_DEVICES[index] move one device to private_clk[index].

    The crossing resets with the bank transport, and an exempt device keeps its
    state behind the same adapter as on the bank clock.
    """
    name = device['name']
    lines = [f'wire {name}_clk = ASYNC_DEVICES[{index}] ? private_clk[{index}] : bus.clk;',
             f'wire {name}_source_n_rst = ASYNC_DEVICES[{index}] ? private_n_rst[{index}] : source_n_rst;',
             f'wire {name}_released;',
             f'soc_reset_leaf {name}_reset(.clk({name}_clk), .source_n_rst({name}_source_n_rst),',
             f'.board_n_rst(board_n_rst), .hold_reset(reset_active && !{exempted}),',
             f'.n_rst({name}_n_rst), .observed({name}_observed), .released({name}_released));',
             f'mmio_if {name}_host();',
             *([f'wire [31:0] {name}_request_levels;'] if 'dma_controller' in device['data'] else []),
             f'if (ASYNC_DEVICES[{index}]) begin : {name}_link',
             '    // Resets the crossing\'s device side with the bank side, also for an exempt device.',
             '    wire crossing_n_rst;',
             f'    soc_reset_leaf crossing_reset(.clk({name}_clk), .source_n_rst({name}_source_n_rst),',
             '    .board_n_rst(board_n_rst), .hold_reset(reset_active), .n_rst(crossing_n_rst),',
             f'    .observed(reset_observed[{index}]), .released(reset_released[{index}]));',
             f'    mmio_cdc bridge(.cpu(devices[{index}]), .peripheral_clk({name}_clk),',
             f'    .peripheral_n_rst(crossing_n_rst), .peripheral({name}_host));']
    if 'dma_controller' in device['data']:
        lines += ['    // Two device-clock flops sample each request level. The level that follows an access',
                  '    // settles here before the master port reports that access complete.',
                  '    (* ASYNC_REG = "TRUE" *) logic [31:0] request_meta;',
                  '    (* ASYNC_REG = "TRUE" *) logic [31:0] request_sync;',
                  f'    always_ff @(posedge {name}_clk or negedge {name}_n_rst) begin',
                  f'        if (!{name}_n_rst) begin', "            request_meta <= '0;",
                  "            request_sync <= '0;", '        end',
                  '        else begin', '            request_meta <= dma_requests;',
                  '            request_sync <= request_meta;', '        end',
                  '    end', f'    assign {name}_request_levels = request_sync;']
    if device['interrupt'] is not None:
        lines += ['    // Two bank-clock flops sample the level; the source holds it until acknowledged.',
                  '    (* ASYNC_REG = "TRUE" *) logic [1:0] irq_sync;',
                  '    always_ff @(posedge bus.clk or negedge bus.n_rst) begin',
                  '        if (!bus.n_rst) begin', "            irq_sync <= 2'b00;", '        end',
                  '        else begin', f'            irq_sync <= {{irq_sync[0], {name}_irq_source}};', '        end',
                  '    end', f'    assign {name}_irq = irq_sync[1];']
    lines += ['end', f'else begin : {name}_direct',
              f'    assign reset_observed[{index}] = {exempted} || {name}_observed;',
              f'    assign reset_released[{index}] = {name}_released;',
              f'    assign {name}_host.clk = devices[{index}].clk;',
              f'    assign {name}_host.n_rst = devices[{index}].n_rst;']
    lines += [f'    assign {name}_host.{field} = devices[{index}].{field};'
              for field in ('valid', 'write', 'address', 'write_data', 'byte_enable')]
    lines += [f'    assign devices[{index}].{field} = {name}_host.{field};' for field in ('ready', 'error', 'read_data')]
    if device['interrupt'] is not None:
        lines.append(f'    assign {name}_irq = {name}_irq_source;')
    if 'dma_controller' in device['data']:
        lines.append(f'    assign {name}_request_levels = dma_requests;')
    lines += ['end', f'mmio_exempt_adapter {name}_transport(.host({name}_host),',
              f'.device_n_rst({name}_n_rst), .device({name}_bus));']
    return lines


def gls_peripheral_outputs(ports):
    """Return observed peripheral output slices, total bit width and trace nibble count."""
    slices = []
    offset = 0
    for name, port in ports.items():
        if port['direction'] != 'output':
            continue
        width = port['width']
        slices.append((name, offset, width))
        offset += width
    nibbles = (offset + 3) // 4
    return slices, offset, nibbles


def emit_ports(layout, ports):
    """Share one generated pin list across the SoC and its flat wrappers."""
    declarations, connections, defaults, gls_connections = [], [], [], []
    slices, output_bits, nibbles = gls_peripheral_outputs(ports)
    output_slices = {name: (offset, width) for name, offset, width in slices}
    for name, port in ports.items():
        width = f"[{port['width'] - 1}:0] " if port['width'] > 1 else ''
        kind = 'wire'
        if port['direction'] == 'input' and port['idle'] in (0, (1 << port['width']) - 1):
            kind = 'tri1' if port['idle'] else 'tri0'
        declarations.append(f"    {port['direction']} {kind} {width}{name},\n")
        connections.append(f'        .{name}({name}),\n')
        idle = f"{port['width']}'d{port['idle']}" if port['direction'] == 'input' else ''
        defaults.extend([f'`ifdef PRISM_CONNECT_{name}\n',
                         f'        .{name}(`PRISM_CONNECT_{name}),\n', '`else\n',
                         f'        .{name}({idle}),\n', '`endif\n'])
        if port['direction'] == 'input':
            gls_connections.append(f'        .{name}({idle}),\n')
        else:
            offset, bits = output_slices[name]
            target = (f'peripheral_output_wires[{offset + bits - 1}:{offset}]' if bits > 1
                      else f'peripheral_output_wires[{offset}]')
            gls_connections.append(f'        .{name}({target}),\n')
    observation = []
    if output_bits:
        observation.append('// Observed SoC peripheral outputs, packed from LSB in manifest order:\n')
        for name, offset, bits in slices:
            span = f'[{offset + bits - 1}:{offset}]' if bits > 1 else f'[{offset}]'
            observation.append(f'//   {span} {name}\n')
        observation.append('`define PRISM_GLS_HAS_PERIPHERAL_OUTPUTS\n')
    else:
        observation.append('// No SoC peripheral outputs to observe.\n')
    observation.extend([
        f'localparam int GLS_PERIPHERAL_OUTPUT_BITS = {output_bits};\n',
        f'localparam int GLS_PERIPHERAL_NIBBLES = {nibbles};\n',
        f'localparam int GLS_PERIPHERAL_TRACE_BITS = {nibbles * 4};\n',
    ])
    for filename, lines in (('soc_ports.vh', declarations), ('soc_connections.vh', connections),
                            ('soc_default_connections.vh', defaults),
                            ('soc_gls_observation.vh', observation),
                            ('soc_gls_connections.vh', gls_connections)):
        layout._write_generated(layout.generated / filename, ''.join(lines))


def sources(layout):
    """SoC-hierarchy compilation units: selected slot components, peripherals and soc_peripherals.sv."""
    result = []
    for path, entry, _ in layout.soc_components.values():
        result += layout.components.sources(path, entry)
    for device in layout.peripherals:
        result += layout.components.sources(device['path'], 'peripheral')
    return list(dict.fromkeys(result + [layout.generated / 'soc_peripherals.sv']))
