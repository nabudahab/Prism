"""Validate a memory-map TOML and generate RTL, C, linker and JSON artifacts.

Called by Layout, software_target.export and package_platformio with an
existing output directory. Writes memory_layout.vh (unless rtl=False),
memory.ld, prism_memory_map.h and memory-map.json, each only when its content
changes. Rejects overlapping reservations, invalid alignment, IRQ identities, DMA
request numbers and register layouts before writing. See docs/manifests.md for map keys."""
import json
import re
from scripts.build import manifests

from scripts.build.registers import layouts, load, render, validate_bindings


def interrupt_sources(values):
    """Software-visible external-controller bit identities, separate from mcause."""
    sources = values.get('interrupts', {})
    if not isinstance(sources, dict):
        raise ValueError('interrupts must map source names to external-controller bits')
    seen = set()
    for name, bit in sources.items():
        if (not re.fullmatch(r'[a-z][a-z0-9_]*', name) or
                type(bit) is not int or not 0 <= bit < 32 or bit in seen):
            raise ValueError('Invalid or duplicate external interrupt source')
        seen.add(bit)
    return sources


def dma_request_lines(values):
    """Software-visible DMA request numbers; a channel's REQUEST field selects one, and 0 means unpaced."""
    lines = values.get('dma_requests', {})
    if not isinstance(lines, dict):
        raise ValueError('dma_requests must map request names to line numbers')
    seen = set()
    for name, number in lines.items():
        if (not re.fullmatch(r'[a-z][a-z0-9_]*', name) or
                type(number) is not int or not 1 <= number < 32 or number in seen):
            raise ValueError('Invalid or duplicate DMA request line; use unique numbers 1 to 31')
        seen.add(number)
    return lines


def exempt_blocks(values, *, rules=()):
    """Validate map-owned block identities and return their bit/address bindings."""
    blocks = values.get('exempt', {})
    if not isinstance(blocks, dict):
        raise ValueError('exempt must map block names to bit and region bindings')
    bits, addresses = set(), set()
    regions = values['mmio']['regions']
    for name, block in blocks.items():
        if (not isinstance(name, str) or not re.fullmatch(r'[a-z][a-z0-9_]*', name) or
                name in ('word', 'mask', 'words') or not isinstance(block, dict)):
            raise ValueError('Invalid exempt block name or binding')
        bit, region, offset = block.get('bit'), block.get('region'), block.get('offset', 0)
        if type(bit) is not int or bit < 0 or bit in bits:
            raise ValueError('Invalid or duplicate exempt bit')
        if not isinstance(region, str) or region not in regions:
            raise ValueError(f'{name}: exempt binding must name an eligible MMIO block')
        if (type(offset) is not int or offset < 0 or offset % 8 or
                offset >= regions[region]['bytes']):
            raise ValueError(f'{name}: invalid exempt block offset')
        address = regions[region]['base'] + offset
        if address in addresses:
            raise ValueError('Duplicate exempt block address')
        bits.add(bit)
        addresses.add(address)
    for path, rule in rules:
        ineligible = rule.get('ineligible_regions')
        capacity, prefix = rule.get('reservation_bytes'), rule.get('prefix_words')
        if (not isinstance(ineligible, list) or
                any(not isinstance(region, str) or not region for region in ineligible) or
                type(capacity) is not int or capacity <= 0 or type(prefix) is not int or prefix < 0):
            raise ValueError(f'{path}: exemptions require ineligible_regions, reservation_bytes and prefix_words')
        if any(block['region'] in ineligible for block in blocks.values()):
            raise ValueError(f'{path}: exempt binding must name an eligible MMIO block')
        if (exempt_words(values) + prefix) * 4 > capacity:
            raise ValueError(f'{path}: Exempt array exceeds the reset source MMIO reservation')
    return blocks


def exempt_words(values):
    """Word count includes sparse identities and the mandatory EXEMPT0 word."""
    return max(1, (max((block['bit'] for block in values.get('exempt', {}).values()), default=0) // 32) + 1)


def always_reset(component):
    """Identify devices whose reset state is coupled to SoC infrastructure."""
    return any(key in component for key in ('reset_source', 'interrupt_controller', 'bus_master'))


def _exempt_rules(root, config, memory_map, regions):
    """Use the installed reset source's rules, or the map's register descriptions."""
    def components(paths):
        return {path: manifests.load_inherited(path, manifests.COMPONENT, ())[0] for path in paths}

    installed = components(dict.fromkeys((root / spec['component']).resolve()
                                         for spec in config.get('peripherals', {}).values()))
    descriptions = components(dict.fromkeys((memory_map.parent / region['registers']).resolve()
                                            for region in regions.values() if region.get('registers')))
    reset_sources = {path: component for path, component in installed.items() if 'reset_source' in component}
    return descriptions, [(path, component['exemptions']) for path, component in
                          (reset_sources or descriptions).items() if 'exemptions' in component]


def mmio_layout(values, *, components=()):
    """Validate disjoint MMIO reservations and selected component requirements."""
    mmio = values['mmio']
    base, size = mmio['base'], mmio['bytes']
    if (type(base) is not int or type(size) is not int or
            not 0 <= base < 2**32 or size <= 0 or base + size > 2**32):
        raise ValueError('Invalid MMIO aperture')
    stride = mmio['peripheral_stride']
    if type(stride) is not int or not 0 < stride < 2**32:
        raise ValueError('MMIO peripheral_stride must be a positive 32-bit byte count')
    regions = mmio['regions']
    if not isinstance(regions, dict):
        raise ValueError('MMIO regions must be a table of named reservations')
    intervals = []
    for name, region in regions.items():
        if not re.fullmatch(r'[a-z][a-z0-9_]*', name) or name in ('ram', 'boot_rom', 'mmio'):
            raise ValueError(f'Invalid or reserved MMIO region name: {name}')
        if not isinstance(region, dict) or not {'base', 'bytes'} <= region.keys():
            raise ValueError(f'MMIO reservation {name} requires base and bytes')
        start, length = region['base'], region['bytes']
        if (type(start) is not int or type(length) is not int or length <= 0 or
                start < base or start + length > base + size):
            raise ValueError(f'Invalid MMIO reservation {name}: check aperture and size')
        for other, low, high in intervals:
            if start < high and low < start + length:
                raise ValueError(f'MMIO reservations overlap: {name} and {other}')
        intervals.append((name, start, start + length))
    for owner, component in components:
        requirements = component.get('mmio_requirements', {})
        required = requirements.get('required_regions', [])
        if (not isinstance(required, list) or
                not all(isinstance(name, str) and re.fullmatch(r'[a-z][a-z0-9_]*', name) for name in required) or
                len(set(required)) != len(required)):
            raise ValueError(f'{owner}: mmio_requirements.required_regions must list unique MMIO region names')
        missing = set(required) - regions.keys()
        if missing:
            raise ValueError(f'{owner}: requires MMIO reservations ' + ', '.join(sorted(missing)))
        if 'slot_bytes' in requirements:
            slot = requirements['slot_bytes']
            if type(slot) is not int or not 0 < slot < 2**32:
                raise ValueError(f'{owner}: mmio_requirements.slot_bytes must be a positive 32-bit byte count')
            if stride != slot:
                raise ValueError(f'{owner}: requires a {slot}-byte MMIO peripheral_stride')
            if base % slot or size % slot:
                raise ValueError(f'{owner}: invalid MMIO aperture: base and size must align to {slot} bytes')
            for name, start, end in intervals:
                if start % slot or end - start != slot:
                    raise ValueError(f'{owner}: Invalid MMIO reservation {name}: requires one aligned {slot}-byte slot')
    return mmio


def generate(root, config, output, *, rtl=True, devices=None, components=()):
    """Validate storage/MMIO geometry and write matching hardware/software map artifacts.

    The map is config['memory'] relative to root.
    `components` supplies (manifest path, record) pairs for additional MMIO checks.
    Returns (map path, parsed map); soc.configure() later adds the backend and bus names.
    With rtl=False, devices restricts software bindings to installed register
    banks and exports their bindings under the installed device names.
    """
    if devices is not None and rtl:
        raise ValueError('Installed-device filtering requires rtl=False')
    reference = config.get('memory')
    if not isinstance(reference, str) or not reference:
        raise ValueError('Memory generation requires a memory manifest path')
    path = (root / reference).resolve()
    label = str(path.relative_to(root) if path.is_relative_to(root) else path)
    values = manifests.memory_map(path)[0]
    if 'stack_bytes' in values:
        raise ValueError('stack_bytes belongs to a software runtime profile, not the SoC memory map')
    mmio = mmio_layout(values, components=components)
    irqs = interrupt_sources(values)
    requests = dma_request_lines(values)
    descriptions, rules = _exempt_rules(root, config, path, mmio['regions'])
    exempt = exempt_blocks(values, rules=rules)
    words = exempt_words(values)
    array_counts = {'exempt_words': words}
    # Check the entire decoded windows for overlap before publishing artifacts.
    intervals = []
    for region in ("rom", "ram"):
        base, size, reserved = (values[f"{region}_{key}"] for key in ("base", "bytes", "reserved_bytes"))
        for suffix, value in (('base', base), ('bytes', size), ('reserved_bytes', reserved)):
            key = f'{region}_{suffix}'
            if type(value) is not int:
                raise ValueError(f'{path}: {key}={value!r}: must be an integer')
            if suffix == 'base' and not 0 <= value < 2**32:
                raise ValueError(f'{path}: {key}={value}: must be a 32-bit byte address')
            if suffix != 'base' and value <= 0:
                raise ValueError(f'{path}: {key}={value}: must be positive')
            if suffix != 'reserved_bytes' and value % 8:
                raise ValueError(f'{path}: {key}={value}: must be a multiple of eight bytes')
        if size > reserved:
            raise ValueError(f'{path}: {region}_bytes={size}: must fit the '
                             f'{region}_reserved_bytes={reserved} window')
        if base + reserved > 2**32:
            raise ValueError(f'{path}: {region}_reserved_bytes={reserved}: window at '
                             f'{region}_base={base} must fit the 32-bit address space')
        intervals.append((base, base + reserved))
    intervals.append((mmio['base'], mmio['base'] + mmio['bytes']))
    for i, (start, end) in enumerate(intervals):
        for other_start, other_end in intervals[i + 1:]:
            if start < other_end and other_start < end:
                raise ValueError("Memory reservations overlap each other or MMIO")
    if 'backend' in values or 'bus' in values:
        raise ValueError('Select memory and bus implementations in SoC components, not the address map')
    symbols = {
        'HART_COUNT': config.get('num_tiles', 1),
        'RAM_BASE': values['ram_base'], 'RAM_LAST': values['ram_base'] + values['ram_reserved_bytes'] - 1,
        'BOOT_ROM_BASE': values['rom_base'], 'BOOT_ROM_LAST': values['rom_base'] + values['rom_reserved_bytes'] - 1,
        'RAM_BYTES': values['ram_bytes'], 'BOOT_ROM_BYTES': values['rom_bytes'],
        'MMIO_BASE': mmio['base'], 'MMIO_LAST': mmio['base'] + mmio['bytes'] - 1,
        'PERIPHERAL_STRIDE': mmio['peripheral_stride'],
    }
    exported_mmio = mmio
    bindings = layouts(path, mmio, array_counts=array_counts)
    for block in exempt.values():
        binding = bindings.get(block['region'])
        if binding and always_reset(descriptions[binding[0]]):
            raise ValueError('Exempt assignment targets an always-reset block')
    if devices is not None:
        # The SDK names installed devices, even when they occupy differently
        # named regions in the address reservations.
        regions = {}
        bindings = {}
        irqs = {}
        exempt = {}
        for device in devices:
            name = device['name']
            regions[name] = {'base': device['base'], 'bytes': device['bytes']}
            if device['data'].get('registers'):
                bindings[name] = (device['path'], load(device['path'], array_counts=array_counts))
            if device['irq_bit'] is not None:
                irqs[name] = device['irq_bit']
            if device['exempt_bit'] is not None:
                if name.upper() in ('WORD', 'MASK', 'WORDS'):
                    raise ValueError(f'Installed peripheral EXEMPT symbol collision: {name}')
                exempt[name] = {'bit': device['exempt_bit'], 'region': name}
        requests = {name: number for name, number in requests.items()
                    if any(name in device.get('dma_requests', {}).values() for device in devices)}
        exported_mmio = {**mmio, 'regions': regions}

    def add_symbol(key, value):
        if key in symbols:
            raise ValueError(f'{path}: memory map symbol collision: PRISM_{key}')
        symbols[key] = value

    for name, region in exported_mmio['regions'].items():
        add_symbol(name.upper() + '_BASE', region['base'])
        add_symbol(name.upper() + '_BYTES', region['bytes'])
    for name, bit in irqs.items():
        prefix = 'IRQ_' + name.upper()
        add_symbol(prefix + '_BIT', bit)
        add_symbol(prefix + '_MASK', 1 << bit)
        add_symbol(prefix + '_CLAIM_ID', bit + 1)
    for name, number in requests.items():
        add_symbol('DMA_REQUEST_' + name.upper(), number)
    add_symbol('WATCHDOG_EXEMPT_WORDS', words)
    for name, block in exempt.items():
        add_symbol('WATCHDOG_EXEMPT_' + name.upper(), block['bit'])
    validate_bindings(bindings, exported_mmio['regions'],
                      (*symbols, 'MEMORY_MAP_H', 'WATCHDOG_EXEMPT_WORD', 'WATCHDOG_EXEMPT_MASK',
                       'RUNTIME_MSIP_SET'))
    sv = '// Generated from ' + label + '; do not edit.\n'
    sv += '`define PRISM_MEMORY_MAP_SOURCE ' + json.dumps(label) + '\n'
    sv += ''.join(f"`define PRISM_{key} 32'h{value:08x}\n" for key, value in symbols.items())
    ld = '/* Generated memory layout; edit ' + label + '. */\nMEMORY {\n'
    ld += f"  ROM (rx) : ORIGIN = 0x{values['rom_base']:08x}, LENGTH = {values['rom_bytes']}\n"
    ld += f"  RAM (rwx) : ORIGIN = 0x{values['ram_base']:08x}, LENGTH = {values['ram_bytes']}\n}}\n"
    ld += f"NUM_HARTS = {config.get('num_tiles', 1)};\nHART_COUNT = NUM_HARTS;\n"
    header = ('/* Generated installed peripheral bindings. */\n' if devices is not None else
              '/* Generated SoC address reservations; no device-presence guarantee. */\n')
    header += '#ifndef PRISM_MEMORY_MAP_H\n#define PRISM_MEMORY_MAP_H\n'
    # Unsuffixed hex constants are usable by C, C++ and preprocessed assembly.
    header += ''.join(f'#define PRISM_{key} 0x{value:08x}\n' for key, value in symbols.items())
    header += ('#define PRISM_WATCHDOG_EXEMPT_WORD(bit) ((bit) / 32)\n'
               '#define PRISM_WATCHDOG_EXEMPT_MASK(bit) (1u << ((bit) % 32))\n')
    header += render(bindings)
    # A standalone map describes register banks. A selected SoC also tells
    # us which bank drives the harts' software interrupts.
    controllers = {name for name, (_, bank) in bindings.items()
                   if bank['interfaces']['software'] == 'prism_irq_registers_v1'}
    if devices is not None:
        controllers.intersection_update(device['name'] for device in devices
                                        if 'interrupt_controller' in device['data'])
    if len(controllers) == 1:
        controller = next(iter(controllers)).upper()
        header += (f'#ifndef __ASSEMBLER__\n#define PRISM_RUNTIME_MSIP_SET (PRISM_{controller}->msip_set)\n'
                   '#endif\n')
    header += '#endif\n'
    description = {'schema_version': 1, 'source': label,
                   'hart_count': config.get('num_tiles', 1),
                   'storage': {region: {'base': values[f'{region}_base'],
                                       'bytes': values[f'{region}_bytes'],
                                       'reserved_bytes': values[f'{region}_reserved_bytes']}
                               for region in ('rom', 'ram')},
                   'mmio': exported_mmio, 'interrupts': irqs, 'dma_requests': requests, 'exempt': exempt,
                   'mmio_semantics': ('installed peripheral bindings' if devices is not None else
                                      'address reservations; device presence is not declared by this map')}
    artifacts = [('memory.ld', ld), ('prism_memory_map.h', header),
                 ('memory-map.json', json.dumps(description, indent=2) + '\n')]
    if rtl:
        artifacts.insert(0, ('memory_layout.vh', sv))
    for filename, content in artifacts:
        manifests.write_changed(output / filename, content)
    return path, values
