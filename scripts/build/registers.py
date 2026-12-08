"""Validate component register layouts and generate software register bindings.

Imported by the memory-map and SDK generators. Component TOML and map bindings
produce C/C++ structs, pointers, assembly constants and portable descriptions.
Rejects invalid names, word offsets, field geometry, extents and symbol collisions."""
import json
from pathlib import Path
import re
import tomllib
from scripts.build import manifests

# Reject C/C++ keywords because generated fields are used directly in both.
KEYWORDS = set('alignas alignof asm auto bool break case catch char class const constexpr '
    'continue default delete do double else enum explicit export extern false float for '
    'friend goto if inline int long mutable namespace new noexcept nullptr operator private '
    'protected public register reinterpret_cast return short signed sizeof static struct '
    'switch template this throw true try typedef typename union unsigned using virtual void '
    'volatile wchar_t while restrict and and_eq bitand bitor compl not not_eq or or_eq '
    'xor xor_eq concept requires co_await co_return co_yield consteval constinit char8_t '
    'char16_t char32_t decltype dynamic_cast static_cast const_cast thread_local '
    'static_assert typeid final override'.split())


def identifier(value):
    if not isinstance(value, str) or not re.fullmatch(r'[a-z][a-z0-9_]*', value) or value in KEYWORDS:
        raise ValueError(f'Invalid register-layout identifier: {value!r}')
    return value


def load(path, *, array_counts=None):
    """Validate word registers, fields and generated C identifiers before returning their software ABI."""
    data, _ = manifests.load_inherited(path, manifests.COMPONENT, ())
    identifier(data.get('name'))
    interfaces = data.get('interfaces')
    if not isinstance(interfaces, dict):
        raise ValueError(f'{path}: registers require interfaces.software')
    identifier(interfaces.get('software'))
    registers = data.get('registers')
    if not isinstance(registers, list) or not registers:
        raise ValueError(f'{path}: registers must be a nonempty array')
    end, names, macros = 0, set(), set()
    expansion = 0
    for reg in registers:
        if not isinstance(reg, dict) or set(reg) - {'name', 'offset', 'access', 'fields', 'count'}:
            raise ValueError(f'{path}: register supports only name, offset, access, count and fields')
        name = identifier(reg.get('name'))
        offset = reg.get('offset')
        if name in names or type(offset) is not int or offset < end or offset % 4 or offset > 0xfffffffc:
            raise ValueError(f'{path}: duplicate, overlapping, unordered or unaligned register {name}')
        if reg.get('access') not in ('ro', 'rw', 'wo'):
            raise ValueError(f'{path}: {name} access must be ro, rw or wo')
        names.add(name)
        count = reg.get('count', 1)
        if isinstance(count, str):
            if count != "exempt_words":
                raise ValueError(f'{path}: unknown register array count {count!r}')
            count = (array_counts or {}).get(count, 1)
            expansion += (count - 1) * 4
        if type(count) is not int or count < 1:
            raise ValueError(f'{path}: register count must be positive')
        if 'count' in reg:
            reg['count'] = count
        end = offset + 4 * count
        symbols = [name.upper() + '_OFFSET']
        if 'count' in reg:
            symbols += [name.upper() + str(word) + '_OFFSET' for word in range(count)]
        bits = 0
        fields = reg.get('fields', {})
        if not isinstance(fields, dict):
            raise ValueError(f'{path}: {name} fields must be a table')
        for field, spec in fields.items():
            identifier(field)
            if not isinstance(spec, dict) or set(spec) != {'lsb', 'width'}:
                raise ValueError(f'{path}: field requires lsb and width')
            low, width = spec.get('lsb'), spec.get('width')
            if type(low) is not int or type(width) is not int or not 0 <= low < 32 or not 1 <= width <= 32 - low:
                raise ValueError(f'{path}: invalid field {name}.{field}')
            mask = ((1 << width) - 1) << low
            if bits & mask:
                raise ValueError(f'{path}: overlapping fields in {name}')
            bits |= mask
            symbols += [name.upper() + '_' + field.upper() + suffix for suffix in ('_SHIFT', '_MASK')]
        if macros.intersection(symbols):
            raise ValueError(f'{path}: generated register macro collision')
        macros.update(symbols)
    if 'register_bytes' in data:
        size = data['register_bytes']
        if type(size) is not int or size <= 0:
            raise ValueError(f'{path}: register_bytes must be a positive integer')
        if end > size + expansion:
            raise ValueError(f'{path}: register layout extent {end} exceeds component register_bytes {size}')
    # Compare and bundle only the software contract; RTL metadata is independent.
    return {'name': data['name'],
            'interfaces': {'software': interfaces['software']},
            'registers': registers}


def drivers(path):
    """Return the absolute C driver headers and sources a component's drivers key lists.

    The SDK exports them for each installed register layout; a header includes
    prism_memory_map.h and a source is compiled into every application."""
    data, _ = manifests.load_inherited(path, manifests.COMPONENT, ('drivers',))
    files = data.get('drivers', [])
    if not isinstance(files, list) or any(not isinstance(name, str) or not name for name in files):
        raise ValueError(f'{path}: drivers must be a list of file paths')
    files = [Path(name) for name in files]
    for name in files:
        if name.suffix not in ('.h', '.c') or not name.is_file():
            raise ValueError(f'{path}: drivers names a missing or non-C file: {name}')
    if len({name.name for name in files}) != len(files):
        raise ValueError(f'{path}: driver file names must be distinct')
    return files


def layouts(memory_map, mmio, *, array_counts=None):
    """Return {region: (description path, layout)} for map regions that name a registers file.

    Regions that share a layout name must bind identical layouts, which render
    emits as one type. Rejects a layout larger than its reservation and generated
    macros that collide with the memory-map symbols.
    """
    result, types = {}, {}
    for region, reservation in mmio['regions'].items():
        reference = reservation.get('registers')
        if reference is None:
            continue
        if not isinstance(reference, str) or not reference:
            raise ValueError(f'{region}: registers must name a TOML file relative to the map')
        path = (Path(memory_map).parent / reference).resolve()
        data = load(path, array_counts=array_counts)
        last = data['registers'][-1]
        extent = last['offset'] + 4 * last.get('count', 1)
        if extent > reservation['bytes']:
            raise ValueError(f'{region}: register layout exceeds reservation')
        name = data['name']
        if name in types and types[name] != data:
            raise ValueError(f'Conflicting register layouts named {name}')
        types[name] = data
        result[region] = (path, data)
    validate_bindings(result, mmio['regions'])
    return result


def validate_bindings(bindings, regions, reserved=()):
    """Reject shared-type conflicts and collisions in the exported PRISM_ namespace."""
    types = {}
    for _, data in bindings.values():
        if data['name'] in types and types[data['name']] != data:
            raise ValueError(f'Conflicting register layouts named {data["name"]}')
        types[data['name']] = data
    names = [region.upper() for region in regions]
    if len(names) != len(set(names)):
        raise ValueError('Peripheral names collide after uppercasing')
    symbols = {f'{region}_{suffix}' for region in names for suffix in ('BASE', 'BYTES')}
    fixed = {'RAM_BASE', 'RAM_LAST', 'RAM_BYTES', 'BOOT_ROM_BASE',
             'BOOT_ROM_LAST', 'BOOT_ROM_BYTES', 'MMIO_BASE', 'MMIO_LAST', 'PERIPHERAL_STRIDE'}
    if symbols.intersection(fixed):
        raise ValueError('Peripheral names collide with memory map symbols')
    symbols.update(('RAM_BASE', 'RAM_LAST', 'RAM_BYTES', 'BOOT_ROM_BASE',
                    'BOOT_ROM_LAST', 'BOOT_ROM_BYTES', 'MMIO_BASE', 'MMIO_LAST',
                    'PERIPHERAL_STRIDE'))
    symbols.update(reserved)
    instances = {region.upper() for region in bindings}
    if symbols.intersection(instances):
        raise ValueError('Register pointers collide with memory map symbols')
    symbols.update(instances)
    for data in types.values():
        prefix = data['name'].upper()
        for reg in data['registers']:
            names = [f"{prefix}_{reg['name'].upper()}_OFFSET"]
            if 'count' in reg:
                names += [f"{prefix}_{reg['name'].upper()}{word}_OFFSET" for word in range(reg['count'])]
            names += [f"{prefix}_{reg['name'].upper()}_{field.upper()}_{suffix}"
                      for field in reg.get('fields', {}) for suffix in ('MASK', 'SHIFT')]
            if symbols.intersection(names):
                raise ValueError('Register macros collide with memory map symbols')
            symbols.update(names)


def render(bindings):
    """Emit assembly-safe constants plus C/C++ word structs and mapped pointers."""
    lines = []
    types = {data['name']: data for _, data in bindings.values()}
    for name, data in types.items():
        prefix = 'PRISM_' + name.upper()
        for reg in data['registers']:
            symbol = prefix + '_' + reg['name'].upper()
            lines.append(f"#define {symbol}_OFFSET 0x{reg['offset']:08x}")
            if 'count' in reg:
                for word in range(reg['count']):
                    lines.append(f"#define {symbol}{word}_OFFSET 0x{reg['offset'] + 4 * word:08x}")
            for field, spec in reg.get('fields', {}).items():
                field_symbol = symbol + '_' + field.upper()
                mask = ((1 << spec['width']) - 1) << spec['lsb']
                lines += [f"#define {field_symbol}_SHIFT {spec['lsb']}",
                          f'#define {field_symbol}_MASK 0x{mask:08x}']
    if not bindings:
        return ''
    lines += ['#ifndef __ASSEMBLER__', '#include <stdint.h>', '#include <stddef.h>']
    for name, data in types.items():
        lines += [f'/* {data["interfaces"]["software"]}; word accesses may have device side effects. */', 'typedef struct {']
        end, gap = 0, 0
        for reg in data['registers']:
            if reg['offset'] > end:
                lines.append(f"    uint32_t _reserved{gap}[{(reg['offset'] - end) // 4}];")
                gap += 1
            qualifier = 'volatile const' if reg['access'] == 'ro' else 'volatile'
            suffix = f"[{reg['count']}]" if 'count' in reg else ''
            lines.append(f"    {qualifier} uint32_t {reg['name']}{suffix}; /* {reg['access']} */")
            end = reg['offset'] + 4 * reg.get('count', 1)
        lines += [f'}} prism_{name}_regs_t;']
        for reg in data['registers']:
            condition = f"offsetof(prism_{name}_regs_t, {reg['name']}) == PRISM_{name.upper()}_{reg['name'].upper()}_OFFSET"
            lines += ['#if defined(__cplusplus)', f'static_assert({condition}, "register offset");',
                      '#else', f'_Static_assert({condition}, "register offset");', '#endif']
    for region, (_, data) in bindings.items():
        lines.append(f"#define PRISM_{region.upper()} ((prism_{data['name']}_regs_t *)(uintptr_t)PRISM_{region.upper()}_BASE)")
    lines += ['#endif /* !__ASSEMBLER__ */']
    return '\n'.join(lines) + '\n'


def description(data, driver_files=()):
    """Serialize a portable component software description without RTL paths."""
    lines = [f'name = {json.dumps(data["name"])}']
    if driver_files:
        lines.append('drivers = [' + ', '.join(map(json.dumps, driver_files)) + ']')
    lines += ['', '[interfaces]',
             f'software = {json.dumps(data["interfaces"]["software"])}']
    for reg in data['registers']:
        lines += ['', '[[registers]]', f'name = {json.dumps(reg["name"])}',
                  f'offset = {reg["offset"]}', f'access = {json.dumps(reg["access"])}']
        if 'count' in reg:
            lines.append(f'count = {json.dumps(reg["count"])}')
        if reg.get('fields'):
            lines.append('[registers.fields]')
            for field, spec in reg['fields'].items():
                lines.append(f'{field} = {{ lsb = {spec["lsb"]}, width = {spec["width"]} }}')
    return '\n'.join(lines) + '\n'


def _toml_key(key):
    return key if re.fullmatch(r'[A-Za-z0-9_-]+', key) else json.dumps(key)


def _toml_value(value):
    if isinstance(value, bool):
        return 'true' if value else 'false'
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, str):
        return json.dumps(value)
    if isinstance(value, list):
        return '[' + ', '.join(map(_toml_value, value)) + ']'
    if not value:
        return '{}'
    return '{ ' + ', '.join(f'{_toml_key(key)} = {_toml_value(item)}' for key, item in value.items()) + ' }'


def _toml_tables(data, prefix=()):
    """Return TOML lines: scalars and leaf tables inline, other tables under headers."""
    lines, nested = [], []
    for key, value in data.items():
        if isinstance(value, dict) and (not prefix or any(isinstance(item, dict) for item in value.values())):
            nested.append((key, value))
        else:
            lines.append(f'{_toml_key(key)} = {_toml_value(value)}')
    for key, value in nested:
        lines += ['', '[' + '.'.join(_toml_key(part) for part in (*prefix, key)) + ']',
                  *_toml_tables(value, (*prefix, key))]
    return lines


def copy_map(source, destination):
    """Copy an editable map and its register descriptions, with their drivers, as a portable bundle.

    A map without extends keeps its text. An inherited map has no single source
    text, so the bundle holds its merged values without extends or comments.
    """
    source, destination = Path(source).resolve(), Path(destination)
    text = source.read_text()
    values, files = manifests.memory_map(source)
    from scripts.build.memory import exempt_words
    bindings = layouts(source, values['mmio'], array_counts={'exempt_words': exempt_words(values)})
    replacements = {}
    for region, (path, data) in bindings.items():
        relative = f'registers/{data["name"]}.toml'
        target = destination.parent / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        template, _ = manifests.load_inherited(path, manifests.COMPONENT, ())
        for reg, original in zip(data['registers'], template['registers']):
            if isinstance(original.get('count'), str):
                reg['count'] = original['count']
        bundled = []
        for driver in drivers(path):
            bundled.append(f'{data["name"]}/{driver.name}')
            (target.parent / bundled[-1]).parent.mkdir(parents=True, exist_ok=True)
            (target.parent / bundled[-1]).write_bytes(driver.read_bytes())
        portable = description(data, bundled)
        if 'exemptions' in template:
            portable += '\n[exemptions]\n' + ''.join(
                f'{key} = {json.dumps(value)}\n' for key, value in template['exemptions'].items())
        target.write_text(portable)
        replacements[values['mmio']['regions'][region]['registers']] = relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    if len(files) > 1:
        # Inherited register paths are absolute after merging; every one names a bound layout.
        for reservation in values['mmio']['regions'].values():
            if 'registers' in reservation:
                reservation['registers'] = replacements[reservation['registers']]
        destination.write_text('\n'.join(_toml_tables(values)) + '\n')
        return
    # Preserve project comments and formatting; TOML permits basic/literal path strings.
    pattern = r"((?:\bregisters|\"registers\"|'registers')\s*=\s*)(\"(?:[^\"\\]|\\.)*\"|'[^']*')"
    def replace(match):
        value = tomllib.loads('path = ' + match[2])['path']
        return match[1] + json.dumps(replacements[value]) if value in replacements else match[0]
    destination.write_text(re.sub(pattern, replace, text))
