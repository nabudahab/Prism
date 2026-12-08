#!/usr/bin/env python3
"""Export a standalone RV32 firmware target from an ISA, map and runtime profile.

Run: python3 scripts/software_target.py --march ISA --output DIR --memory-map FILE [--abi ABI] [--hart-count N] [--runtime TOML]
     python3 scripts/software_target.py --soc SOC.toml --output DIR
The default runtime is boot/runtime.toml and the default hart count is one. --soc takes the ISA, ABI,
map, hart count and boot service runtime from that SoC manifest, as make sdk does. sdk.py, firmware.py app
and the PlatformIO SDK call export(). Writes headers, including prism_harts.h
with each hart's ISA, compiler.mk, linker inputs, runtime copies,
installed-device drivers and software-target.json; rejects invalid RAM/stack bounds, register
layouts and unmet runtime ISA requirements."""
import argparse
import hashlib
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build import isa, manifests
from scripts.build.manifests import write_changed
from scripts.build.memory import generate
from scripts.build.registers import drivers, layouts

DRIVER_HEADER = 'prism_drivers.h'


def export_interrupt_handlers(output, interrupts):
    handlers = {name: f'{name}_irq_handler' for name in sorted(interrupts)}
    for handler in handlers.values():
        if handler in ('timer_irq_handler', 'software_irq_handler', 'external_irq_handler'):
            raise ValueError(f'Generated interrupt handler {handler} collides with a runtime callback')
    header = ['#ifndef PRISM_IRQ_HANDLERS_H', '#define PRISM_IRQ_HANDLERS_H',
              '#ifdef __cplusplus', 'extern "C" {', '#endif']
    header += [f'void {handler}(void);' for handler in handlers.values()]
    header += ['#ifdef __cplusplus', '}', '#endif', '#endif']
    write_changed(output / 'prism_irq_handlers.h', '\n'.join(header) + '\n')

    source = ['#include <stdint.h>', '#include "prism_memory_map.h"',
              '#include "prism_irq_handlers.h"', '', 'extern void external_irq_handler(void);']
    source += [f'extern void {handler}(void) __attribute__((weak));' for handler in handlers.values()]
    source += ['', 'void prism_dispatch_external_irq(uint32_t claim_id)', '{', '    switch (claim_id) {']
    for name, handler in handlers.items():
        source += [f'        case PRISM_IRQ_{name.upper()}_CLAIM_ID: {{',
                   f'            if ({handler}) {{', f'                {handler}();',
                   '                return;', '            }', '            break;', '        }', '']
    source += ['        default: {', '            break;', '        }', '    }',
               '    external_irq_handler();', '}']
    dispatcher = output / 'prism_irq_dispatch.c'
    write_changed(dispatcher, '\n'.join(source) + '\n')
    return str(dispatcher)


def misa_value(extensions):
    """MISA for RV32 with these extensions: MXL=1 in bits 31:30, one bit per letter A-Z."""
    value = 1 << 30
    for extension in extensions:
        if len(extension) == 1:
            value |= 1 << (ord(extension) - ord('a'))
        elif extension.startswith('x'):
            value |= 1 << (ord('x') - ord('a'))
    return value


def compiler_makefile(target):
    """Render compiler.mk: the profile every hart runs and each hart's own march."""
    lines = ['# Generated compiler recommendations; projects own their build flags.',
             f"PRISM_MARCH := {target['compiler']['march']}",
             f"PRISM_ABI := {target['compiler']['abi']}"]
    lines += [f"PRISM_HART{hart['hart']}_MARCH := {hart['march']}" for hart in target['harts']]
    return '\n'.join(lines) + '\n'


def harts_header(harts):
    """Render prism_harts.h, which names each hart's ISA for mhartid dispatch.

    PRISM_HART<n>_HAS_<EXT> is 1 or 0 for every extension that any hart
    implements, so code can test an extension that only some harts have.
    prism_memory_map.h defines PRISM_HART_COUNT.
    """
    extensions = list(dict.fromkeys(extension for hart in harts for extension in hart['native_extensions']))
    lines = ['/* Generated per-hart ISA profiles; regenerate them with the SoC. */',
             '#ifndef PRISM_HARTS_H', '#define PRISM_HARTS_H', '', '#include <stdint.h>']
    for hart in harts:
        number = hart['hart']
        lines += ['', f'#define PRISM_HART{number}_MARCH "{hart["march"]}"',
                  f'#define PRISM_HART{number}_MISA 0x{hart["misa"]:08x}u']
        lines += [f'#define PRISM_HART{number}_HAS_{extension.upper()} '
                  f'{int(extension in hart["native_extensions"])}' for extension in extensions]
    values = ', '.join(f'0x{hart["misa"]:08x}u' for hart in harts)
    lines += ['', '/* MISA of each hart, indexed by mhartid. */',
              f'static const uint32_t prism_hart_misa[] __attribute__((unused)) = {{{values}}};',
              '', '#endif']
    return '\n'.join(lines) + '\n'


def export_drivers(output, components, reserved):
    """Copy the drivers of each component manifest in components into output.

    Writes prism_drivers.h, which includes every copied header, and returns the
    source files in copy order. Deletes drivers that the previous export listed and this one
    does not, so a removed device's driver neither compiles nor shadows a header."""
    files = [source for path in dict.fromkeys(map(Path, components)) for source in drivers(path)]
    names = [source.name for source in files]
    if len(names) != len(set(names)) or reserved.intersection(names):
        raise ValueError('Driver file names must be unique across installed components and must not '
                         'reuse a runtime or generated file name: ' + ', '.join(sorted(names)))
    descriptor = output / 'software-target.json'
    previous = json.loads(descriptor.read_text()).get('drivers', []) if descriptor.is_file() else []
    for name in set(previous) - set(names):
        if Path(name).name == name:
            (output / name).unlink(missing_ok=True)
    for source in files:
        write_changed(output / source.name, source.read_bytes())
    guard = ['#ifndef PRISM_DRIVERS_H', '#define PRISM_DRIVERS_H']
    includes = [f'#include "{name}"' for name in names if name.endswith('.h')]
    write_changed(output / DRIVER_HEADER, '\n'.join(
        ['/* Generated: the driver header of each installed register layout. */', *guard, *includes,
         '#endif']) + '\n')
    return files


def export(memory_map, march, output, *, abi=None, runtime=None, selected_layout=None, hart_count=1):
    """Write the target into output and return the software-target.json descriptor.

    Standalone ISA/map inputs validate spelling and runtime requirements;
    hart_count sets the number of per-hart stack reservations.
    selected_layout supplies validated hardware, hart count and installed-device bindings
    for SDK setup. Files are rewritten only when their content changes.
    """
    memory_map = Path(memory_map).resolve()
    output = Path(output).resolve()
    runtime = Path(runtime).resolve() if runtime else ROOT / 'boot/runtime.toml'
    requested = isa.parse(march)
    if abi is None and selected_layout is not None:
        compiler = selected_layout.software_target['compiler']
        if compiler['march'] == march:
            abi = compiler['abi']
    abi = isa.validate_abi(requested, abi)
    extensions = set(isa.implied_extensions(requested))
    profile = manifests.load(runtime, manifests.RUNTIME)
    missing = set(profile['required_native_extensions']) - extensions
    if missing:
        raise ValueError('Runtime requires ISA extensions: ' + ', '.join(sorted(missing)))
    if profile.get('emulated_extensions'):
        raise ValueError('This exporter supplies no instruction-emulation runtime')
    memory, map_files = manifests.memory_map(memory_map)
    stack = profile['stack_bytes']
    count = selected_layout.config.get('num_tiles', 1) if selected_layout is not None else hart_count
    if type(count) is not int or count < 1:
        raise ValueError('hart_count must be an integer of at least 1')
    if (type(stack) is not int or not 512 <= stack or stack % 16 or
            stack * count >= memory['ram_bytes']):
        raise ValueError('Runtime stack_bytes must be a multiple of 16, at least 512 and smaller than RAM')
    if profile.get('application_abi') != 'prism_ram_app_v4' or 'startup' in profile:
        raise ValueError('Runtime must use prism_ram_app_v4 with ROM startup')
    sources = {'linker': (runtime.parent / profile['linker']).resolve()}
    extras = [(runtime.parent / name).resolve()
              for group in ('sources', 'headers') for name in profile.get(group, [])]
    reserved = {'ram_start.S', 'linker.ld', 'riscv.h', 'unchecked.h', 'prism_memory_map.h',
                'prism_irq_handlers.h', 'prism_irq_dispatch.c', 'prism_harts.h', 'prism_clocks.h', DRIVER_HEADER}
    if len({p.name for p in extras}) != len(extras) or any(p.name in reserved for p in extras):
        raise ValueError('Runtime source/header basenames must be unique and not reserved')
    for path in extras:
        if not path.is_file():
            raise ValueError(f'Missing runtime source/header: {path}')
    for key, path in sources.items():
        if not path.is_file():
            raise ValueError(f'Missing runtime {key}: {path}')
    output.mkdir(parents=True, exist_ok=True)
    config = dict(selected_layout.config) if selected_layout is not None else {'num_tiles': count}
    generate(memory_map.parent, {**config, 'memory': memory_map.name}, output, rtl=False,
             devices=selected_layout.peripherals if selected_layout is not None else None)
    memory_description = json.loads((output / 'memory-map.json').read_text())
    dispatcher = export_interrupt_handlers(output, memory_description['interrupts'])
    headers = [ROOT / 'firmware/include' / name for name in ('riscv.h', 'unchecked.h')]
    for header in headers:
        write_changed(output / header.name, header.read_bytes())
    # Delete files that older exporters wrote here; left in place they would
    # shadow the exported headers and linker inputs.
    (output / 'prism_riscv.h').unlink(missing_ok=True)
    for retired in ('ram_app.ld', 'ram_start.S', 'trap_entry.S', 'trap.c', 'application.c', 'boot_abi.h'):
        (output / retired).unlink(missing_ok=True)
    components = ([device['path'] for device in selected_layout.peripherals
                   if device['data'].get('registers')] if selected_layout is not None else
                  [path for path, _ in layouts(memory_map, memory['mmio']).values()])
    driver_inputs = export_drivers(output, components, reserved | {p.name for p in extras})
    register_inputs = [source for path in components
                       for source in manifests.load_inherited(path, manifests.COMPONENT, ())[1]]
    write_changed(output / 'runtime.ld', f'/* Software-owned stack/workspace allocation. */\nSTACK_SIZE = {stack};\n')
    # A SoC supplies each hart's own profile; a standalone target runs march on every hart.
    if selected_layout is not None:
        from scripts.build.software import hart_profiles
        harts = hart_profiles(selected_layout)
    else:
        harts = [{'hart': hart, 'core': None, 'march': march, 'misa': misa_value(extensions),
                  'native_extensions': list(isa.implied_extensions(requested))} for hart in range(count)]
    write_changed(output / 'prism_harts.h', harts_header(harts))
    write_changed(output / 'compiler.mk', compiler_makefile({'compiler': {'march': march, 'abi': abi}, 'harts': harts}))
    destination = output / 'linker.ld'
    if sources['linker'] != destination:
        write_changed(destination, sources['linker'].read_bytes())
    for path in extras:
        write_changed(output / path.name, path.read_bytes())
    runtime_sources = [str(output / Path(name).name) for name in profile.get('sources', [])]
    runtime_sources.append(dispatcher)
    runtime_sources += [str(output / path.name) for path in driver_inputs if path.suffix == '.c']
    descriptor = {
        'schema': 'prism_software_target_v1',
        'hart_count': count,
        'compiler': {'march': march, 'abi': abi},
        'harts': harts,
        'memory_map': memory_description,
        'drivers': [path.name for path in driver_inputs],
        'runtime': {'name': profile['name'], 'stack_bytes': stack,
                    'application_abi': profile['application_abi'],
                    'required_native_extensions': profile['required_native_extensions'],
                    'emulated_extensions': [], 'sources': runtime_sources},
        'artifacts': {key: str(output / filename) for key, filename in (
            ('header', 'prism_memory_map.h'), ('isa_header', 'riscv.h'), ('harts_header', 'prism_harts.h'),
            ('linker_regions', 'memory.ld'),
            ('runtime_linker', 'runtime.ld'), ('linker', 'linker.ld'))},
        'inputs': {str(path): hashlib.sha256(path.read_bytes()).hexdigest()
                   for path in (*map_files, runtime, *sources.values(), *extras, *headers, *register_inputs,
                                *driver_inputs)},
        'limitations': [
            'ISA selection is a compiler request; hardware compatibility is not checked.',
            'The map declares address reservations, not installed peripheral presence.',
            'The programmed loader must use the same RAM map and protected workspace.',
        ],
    }
    write_changed(output / 'software-target.json', json.dumps(descriptor, indent=2) + '\n')
    return descriptor


def read_target(path):
    """Validate application RAM bounds without importing RTL/board configuration."""
    target = json.loads(Path(path).read_text())
    if target.get('schema') != 'prism_software_target_v1':
        raise ValueError('Expected a standalone prism_software_target_v1 descriptor')
    try:
        ram = target['memory_map']['storage']['ram']
        base, size, stack = ram['base'], ram['bytes'], target['runtime']['stack_bytes']
        count = target.get('hart_count', 1)
    except (KeyError, TypeError) as error:
        raise ValueError('Standalone target is missing RAM bounds or runtime stack metadata') from error
    if (any(type(value) is not int for value in (base, size, stack, count)) or
            not 0 <= base < 2**32 or size <= 0 or base + size > 2**32 or
            count < 1 or not 512 <= stack or stack * count >= size or stack % 16):
        raise ValueError('Invalid standalone target RAM bounds or stack reservation')
    if target['runtime'].get('application_abi') != 'prism_ram_app_v4':
        raise ValueError('Target requires prism_ram_app_v4; regenerate the SDK or software target')
    return target


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--soc', type=Path, help='SoC manifest supplying every other setting')
    parser.add_argument('--memory-map', type=Path, help='memory-map manifest; required without --soc')
    parser.add_argument('--march', help='compiler ISA, e.g. rv32i_zicsr_zifencei; required without --soc')
    parser.add_argument('--abi')
    parser.add_argument('--hart-count', type=int, help='number of harts; defaults to one without --soc')
    parser.add_argument('--runtime', type=Path, help='application ABI/linker/workspace profile')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    explicit = [name for name in ('memory_map', 'march', 'abi', 'runtime', 'hart_count')
                if getattr(args, name) is not None]
    if args.soc and explicit:
        parser.error('--soc supplies the map, ISA, ABI, runtime and hart count; remove --' +
                     explicit[0].replace('_', '-'))
    if not args.soc and (args.march is None or args.memory_map is None):
        parser.error('give --march and --memory-map, or --soc to take both from a SoC manifest')
    try:
        if args.soc:
            from scripts.build.layout import Layout
            from scripts.build.software import boot_service, runtime_profile
            layout = Layout(args.soc)
            compiler = layout.software_target['compiler']
            profile = runtime_profile(layout, boot_service(layout)['runtime'])
            export(layout.memory_path, compiler['march'], args.output, abi=compiler['abi'],
                   runtime=profile['profile'], selected_layout=layout)
        else:
            export(args.memory_map, args.march, args.output, abi=args.abi, runtime=args.runtime,
                   hart_count=args.hart_count if args.hart_count is not None else 1)
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f'{error}\n')
    print(f'Software target: {args.output.resolve() / "software-target.json"}')


if __name__ == '__main__':
    main()
