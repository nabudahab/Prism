"""Bind tracked SoC fixtures to installed peripheral roles.

SoC assembly calls generate to write fixture wiring and C and SystemVerilog bindings.
The case runner uses the same role bindings for input substitutions, and
covered_parts resolves covers tags for make sim COVERS and CI planning. Device
ports come from component manifests and addresses come from the memory map.
"""
from scripts.build.software import service_uart


def machine_timer(layout):
    """Return the device wired to the harts' timer interrupt input, if any."""
    return next((device for device in layout.peripherals if device.get('interrupt') == 'timer' and
                 device['data'].get('interrupt', {}).get('kind') == 'timer'), None)


def roles(layout):
    """Assign each bench role one installed device that exposes its required pins."""
    # The harts and boot service use specific devices even if another bank
    # advertises the same role at the preferred address.
    wired = [d for d in (machine_timer(layout), service_uart(layout)) if d is not None]
    priority = {d['name'] for d in wired}
    components = {d['path']: [] for d in wired}
    for device in layout.peripherals:
        components.setdefault(device['path'], []).append(device)
    result = {}
    for devices in components.values():
        used = set()
        for role in devices[0]['data'].get('bench_roles', []):
            name = role['name']
            if name in result:
                continue
            preferred = layout.memory['mmio']['regions'].get(name, {}).get('base')
            device = min((device for device in devices if device['name'] not in used
                          and role['pins'].keys() <= device['connections'].keys()),
                         key=lambda device: (device['name'] not in priority, device['base'] != preferred, device['base']),
                         default=None)
            if device is not None:
                result[name] = device
                used.add(device['name'])
    return result


def role_pins(selected):
    """Yield each fixture signal and the corresponding logical SoC port."""
    for alias, device in selected.items():
        pins = next(role['pins'] for role in device['data']['bench_roles'] if role['name'] == alias)
        for pin, signal in pins.items():
            yield signal, device['connections'][pin]


def covered_parts(layout, tag):
    """Return the tiles and the component manifests that a covers tag names.

    coherent and fabric_masters name the fabric's coherent interface and its
    bus master ports, so each names the fabric only in a SoC that has them.
    Both lists are empty when the SoC does not install the part."""
    if tag == 'tile':
        return (layout.tiles if getattr(layout, 'multitile', False) else [layout]), []
    fabric = {'fabric': True, 'coherent': 'coherent' in layout.fabric.get('interfaces', {}),
              'fabric_masters': bool(layout.bus_masters)}
    if tag in fabric:
        return [], [layout.fabric_path] if fabric[tag] else []
    if tag in layout.soc_components:
        return [], [layout.soc_components[tag][0]]
    device = roles(layout).get(tag)
    return [], [device['path']] if device else []


def require_covered(layout, tag):
    """Return covered_parts, or raise with the tags of the parts that this SoC installs."""
    from scripts.build.bench_cases import integration_benches
    parts = covered_parts(layout, tag)
    if any(parts):
        return parts
    known = {name for bench in integration_benches(layout) for case in bench.cases for name in case.get('covers', [])}
    installed = sorted(name for name in known | roles(layout).keys() | layout.soc_components.keys()
                       if any(covered_parts(layout, name)))
    problem = f'names a part that {layout.config_path} does not install' if tag in known else 'is an unknown tag'
    raise ValueError(f'sim: COVERS={tag} {problem}. Installed tags: ' + ', '.join(installed))


def generate(layout):
    from scripts.build.bench_cases import integration_benches

    selected = roles(layout)
    names = set(selected)
    parts = layout.soc_components.keys() | {'tile', 'fabric', 'coherent', 'fabric_masters'}
    for bench in integration_benches(layout):
        for case in bench.cases:
            names.update(set(case.get('covers', [])) - parts)
            for key in ('devices', 'device_interrupts', 'exempt'):
                names.update(case.get('when', {}).get(key, []))
    masters = {name: index for index, name in enumerate(layout.bus_masters)}
    facts = []
    firmware = ['#ifndef SOC_BENCH_BINDINGS_H', '#define SOC_BENCH_BINDINGS_H']
    # The upload and restart programs reply on the service port even when
    # its device has no role in the peripheral tests.
    console = service_uart(layout)
    if console is not None:
        firmware.append(f"#define BENCH_BOOT_UART_BASE 0x{console['base']:08x}u")
    for alias in sorted(names):
        device = selected.get(alias)
        facts.append(f'`define BENCH_HAS_{alias.upper()} {int(device is not None)}')
        facts.append(f"`define BENCH_{alias.upper()}_BASE 32'h{device['base'] if device else 0:08x}")
        source = device['irq_bit'] if device else None
        facts.append(f'`define BENCH_HAS_IRQ_{alias.upper()} {int(source is not None)}')
        facts += [f"`define BENCH_IRQ_{alias.upper()}_BIT 32'd{source or 0}",
                  f"`define BENCH_IRQ_{alias.upper()}_MASK 32'h{(1 << source) if source is not None else 0:08x}",
                  f"`define BENCH_IRQ_{alias.upper()}_CLAIM_ID 32'd{source + 1 if source is not None else 0}",
                  f"`define BENCH_EXEMPT_{alias.upper()} {device['exempt_bit'] if device and device['exempt_bit'] is not None else 0}"]
        index = layout.peripherals.index(device) if device else 0
        facts.append(f'`define BENCH_{alias.upper()}_DEVICE_INDEX {index}')
        if device is None or device['name'] in masters:
            master = masters[device['name']] if device else 0
            facts.append(f'`define BENCH_{alias.upper()}_MASTER_INDEX {master}')
        if device is not None:
            # Boot applications use the installed SDK names. Raw RAM programs
            # see the reservation map, so give them the bank address directly.
            role = alias.upper()
            firmware.append(f"#define BENCH_{role}_ADDRESS 0x{device['base']:08x}u")
            if device['data'].get('registers'):
                firmware.append(f"#define BENCH_{role}_REGS PRISM_{device['name'].upper()}")
            if source is not None:
                firmware += [f"#define BENCH_IRQ_{role}_HANDLER {device['name']}_irq_handler",
                             f"#define BENCH_IRQ_{role}_BIT {source}",
                             f"#define BENCH_IRQ_{role}_MASK 0x{1 << source:08x}u"]
    aliases = {}
    signals = set()
    for signal, port in role_pins(selected):
        aliases.setdefault(port, []).append(signal)
        signals.add(signal)
    connections = []
    for name, port in layout.assembly['peripheral_ports'].items():
        idle = f"{port['width']}'d{port['idle']}" if port['direction'] == 'input' else ''
        # A second bank can have a port named after a signal bound elsewhere.
        if name not in aliases and name in signals:
            connections.append(f'    .{name}({idle}),')
            continue
        # Shared inputs have one DUT port. Use the first driver this fixture supplies.
        for index, signal in enumerate(dict.fromkeys(aliases.get(name, [name]))):
            guard = '`ifdef' if index == 0 else '`elsif'
            connections += [f'{guard} PRISM_CONNECT_{signal}', f'    .{name}(`PRISM_CONNECT_{signal}),']
        connections += ['`else', f'    .{name}({idle}),', '`endif']
    layout._write_generated(layout.generated / 'soc_bench_bindings.h', '\n'.join([*firmware, '#endif', '']))
    layout._write_generated(layout.generated / 'soc_bench_bindings.vh', '\n'.join(facts) + '\n')
    layout._write_generated(layout.generated / 'soc_bench_connections.vh', '\n'.join(connections) + '\n')
