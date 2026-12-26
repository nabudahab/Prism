"""Generate manifest settings and evaluate the core's native SystemVerilog ISA.

The requested ISA supplies extension flags; microarchitecture values supply
package macros. Elaboration derives native extensions from the decode/generate
parameters and validates the requested compiler profile against that hardware.
"""
import json
import os
from pathlib import Path
import re
from string import ascii_lowercase
import subprocess
import tempfile
import xml.etree.ElementTree as ET


# Canonical single-letter order used by GCC. G is a shorthand base.
SINGLE_LETTER_ORDER = 'mafdqlcbkjtpvnh'
ABI_REQUIRED_EXTENSIONS = {
    'ilp32': (),
    'ilp32f': ('f',),
    'ilp32d': ('d',),
    'ilp32e': ('e',),
}
IMPLICATIONS = {
    ('g',): ('i', 'm', 'a', 'f', 'd', 'zicsr', 'zifencei'),
    ('m',): ('zmmul',),
    ('a',): ('zalrsc', 'zaamo'),
    ('c',): ('zca',),
    ('c', 'f'): ('zcf',),
    ('c', 'd'): ('zcd',),
    ('b',): ('zba', 'zbb', 'zbs'),
    ('d',): ('f',),
    ('q',): ('d',),
}


def parse(march):
    """Read a lowercase RV32 march and expand the G shorthand."""
    if not isinstance(march, str) or not march.startswith(('rv32i', 'rv32e', 'rv32g')):
        raise ValueError(f'Expected RV32 ISA starting with rv32i, rv32e or rv32g, got {march!r}')
    base = march[4]
    extensions = dict.fromkeys(IMPLICATIONS[('g',)] if base == 'g' else (base,))
    last_letter = 'd' if base == 'g' else ''
    single_letters = set(SINGLE_LETTER_ORDER + 'ieg')
    named = False
    for index, part in enumerate(march[5:].split('_')):
        if index == 0 and not part:
            continue
        if (re.search(r'[0-9]+(?:p[0-9]*)?$', part) or
                re.match(fr'[{SINGLE_LETTER_ORDER}ieg]*[0-9]', part)):
            raise ValueError(f'{march!r}: version suffixes are unsupported near {part!r}')
        if part and set(part) <= single_letters:
            if named:
                raise ValueError(f'{march!r}: single-letter extensions {part!r} follow a named extension')
            for letter in part:
                if letter in extensions or letter in 'ieg':
                    raise ValueError(f'{march!r}: repeated or conflicting base/extension {letter!r}')
                if last_letter and SINGLE_LETTER_ORDER.index(letter) < SINGLE_LETTER_ORDER.index(last_letter):
                    raise ValueError(f'{march!r}: extension {letter!r} must precede {last_letter!r}')
                extensions[letter] = None
                last_letter = letter
        elif index and re.fullmatch(r'[zsx][a-z0-9]*[a-z]', part):
            if part in extensions:
                raise ValueError(f'{march!r}: repeated extension {part!r}')
            extensions[part] = None
            named = True
        else:
            raise ValueError(f'{march!r}: invalid extension spelling {part!r}')
    return tuple(extensions)


def implied_extensions(extensions):
    """Include the extensions implied by the implemented or requested ISA."""
    expanded = dict.fromkeys(extensions)
    while True:
        count = len(expanded)
        for required, implied in IMPLICATIONS.items():
            if all(extension in expanded for extension in required):
                for extension in implied:
                    expanded[extension] = None
        if len(expanded) == count:
            return tuple(expanded)


def format_march(extensions):
    """Build an RV32 march from a set of extensions that includes its base."""
    letters = ''.join(letter for letter in 'ie' + SINGLE_LETTER_ORDER if letter in extensions)
    named = ''.join('_' + name for name in sorted(extensions) if len(name) > 1)
    return 'rv32' + letters + named


def minimal_march(extensions):
    """Format extensions as a march without named extensions that a listed one implies."""
    implied = {name for required, names in IMPLICATIONS.items()
               if all(extension in extensions for extension in required) for name in names}
    return format_march([extension for extension in extensions
                         if len(extension) == 1 or extension not in implied])


def common_profile(capabilities_list):
    """Return the compiler profile that every hart with these capabilities executes.

    The base is E when any hart uses RV32E, whose registers RV32I harts also
    have, and I otherwise. native_extensions holds the extensions every hart
    implements, after implications; a custom extension stays only when every
    hart implements it. march holds those that every hart's compiler_march
    requests, or its native_extensions when it has no compiler_march, so the
    compiler accepts it. The ABI is the one all harts declare when the common
    extensions support it, and the base's default otherwise. Returns march,
    abi, native_extensions and custom_extensions.
    """
    if not capabilities_list:
        raise ValueError('A common ISA profile needs at least one hart')
    natives = [implied_extensions(capabilities['native_extensions']) for capabilities in capabilities_list]
    requests = [implied_extensions(parse(capabilities['compiler_march'])) if 'compiler_march' in capabilities
                else native for capabilities, native in zip(capabilities_list, natives)]
    base = 'e' if any('e' in native for native in natives) else 'i'

    def held_by_every(sets):
        return implied_extensions((base, *(extension for extension in sets[0]
                                           if extension not in ('i', 'e') and
                                           all(extension in other for other in sets[1:]))))

    native_extensions = held_by_every(natives)
    extensions = held_by_every(requests)
    custom = [extension for extension in capabilities_list[0].get('custom_extensions', [])
              if all(extension in capabilities.get('custom_extensions', []) for capabilities in capabilities_list)]
    abis = {capabilities.get('compiler_abi') for capabilities in capabilities_list}
    abi = validate_abi(extensions)
    if len(abis) == 1:
        try:
            abi = validate_abi(extensions, abis.pop())
        except ValueError:
            pass
    return {'march': minimal_march(extensions), 'abi': abi,
            'native_extensions': list(native_extensions), 'custom_extensions': custom}


def validate_abi(extensions, abi=None):
    """Return an ABI that the requested RV32 profile can execute."""
    reduced = extensions[0] == 'e'
    if abi is None:
        return 'ilp32e' if reduced else 'ilp32'
    if not isinstance(abi, str) or abi not in ABI_REQUIRED_EXTENSIONS:
        raise ValueError(f'Invalid RV32 ABI {abi!r}; expected ilp32, ilp32e, ilp32f or ilp32d')
    if reduced != (abi == 'ilp32e'):
        raise ValueError(f'ABI {abi!r} is incompatible with RV32{extensions[0].upper()}; RV32E uses ilp32e')
    for required in ABI_REQUIRED_EXTENSIONS[abi]:
        if required not in implied_extensions(extensions):
            raise ValueError(f'ABI {abi!r} requires the {required.upper()} extension')
    return abi


def configuration(core, package):
    """Render manifest settings; each package consumes the macros it implements."""
    values = core.get('microarchitecture', {})
    if 'microarchitecture_options' in core:
        from scripts.build.microarchitecture import resolve
        values = resolve(core, package)
        missing = core['microarchitecture_options'].keys() - values.keys()
        if missing:
            raise ValueError(f'{package}: missing microarchitecture settings: {", ".join(sorted(missing))}')
    march = core.get('isa')
    source = Path(package).read_text()
    if 'microarchitecture_options' not in core:
        unread = [name for name in values if not re.search(rf'`PRISM_CORE_{re.escape(name)}\b', source)]
        if unread:
            raise ValueError(f'{package}: reads no microarchitecture setting named ' + ', '.join(sorted(unread)))
    lines = ['`ifndef PRISM_CORE_CONFIG_VH', '`define PRISM_CORE_CONFIG_VH']
    if march is not None:
        try:
            extensions = set(parse(march))
        except ValueError as error:
            raise ValueError(f'{package}: isa: {error}') from error
        names = set(ascii_lowercase) | extensions
        names.update(name.lower() for name in re.findall(r'`PRISM_ISA_([A-Z][A-Z0-9]*)\b', source))
        for name in sorted(names):
            value = "1'b1" if name in extensions else "1'b0"
            lines.append(f'`define PRISM_ISA_{name.upper()} {value}')
    for name, value in sorted(values.items()):
        if not re.fullmatch(r'[A-Z][A-Z0-9_]*', name):
            raise ValueError(f'{package}: invalid parameter name {name}')
        macro = 'PRISM_CORE_' + name
        if type(value) is bool:
            literal = "1'b1" if value else "1'b0"
        elif type(value) is int and -(2**31) <= value < 2**31:
            literal = f"32'sd{value}" if value >= 0 else f"-32'sd{-value}"
        elif isinstance(value, str):
            literal = json.dumps(value)
        else:
            raise ValueError(f'{package}: parameter {name} requires a boolean, signed 32-bit integer or string')
        lines.append(f'`define {macro} {literal}')
    lines.append('`endif')
    return '\n'.join(lines) + '\n'


def evaluate(package, include_dirs, *, privilege_modes=()):
    """Return ISA_MARCH, ISA_EXTENSIONS, ISA_CUSTOM_EXTENSIONS, RESERVATION_BYTES and RETIREMENT_LANES.

    RESERVATION_BYTES is None for a package that does not declare it.
    RETIREMENT_LANES, the most retirement records the core publishes in one
    report cycle, is 1 for a package that does not declare it."""
    package = Path(package).resolve()
    if package.name != 'core_uarch_pkg.vh' or not package.is_file():
        raise ValueError(f'{package}: uarch must name the core\'s core_uarch_pkg.vh')
    declares_reservation = re.search(r'\bRESERVATION_BYTES\b', package.read_text()) is not None
    # Read elaborated constants so generated macros and SV expressions resolve
    # the same way they do when the core compiles.
    with tempfile.TemporaryDirectory(prefix='prism-uarch-') as directory:
        root = Path(directory)
        probe = root / 'prism_uarch_probe.sv'
        xml = root / 'probe.xml'
        source = (f'`include {json.dumps(str(package))}\n'
            'module prism_uarch_probe;\n'
            '    localparam string PRISM_MARCH = core_uarch_pkg::ISA_MARCH;\n'
            '    localparam logic [25:0] PRISM_EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS;\n'
            '    localparam string PRISM_CUSTOM = core_uarch_pkg::ISA_CUSTOM_EXTENSIONS;\n'
            + ('    localparam int PRISM_RESERVATION = core_uarch_pkg::RESERVATION_BYTES;\n'
               if declares_reservation else '')
            )
        # An untyped parameter preserves the declaration's elaborated width.
        probe.write_text(source + '    localparam PRISM_LANES = core_uarch_pkg::RETIREMENT_LANES;\nendmodule\n')
        command = [os.environ.get('VERILATOR', 'verilator'), '--xml-only', '--xml-output', str(xml),
                   '--top-module', 'prism_uarch_probe', '-Wno-fatal',
                   *('-I' + str(path) for path in include_dirs), str(probe)]
        declares_lanes = True
        try:
            result = subprocess.run(command, capture_output=True, text=True)
            # XML drops packages whose constants have been inlined. Retry
            # without the optional reference only for a missing-symbol error.
            errors = [line for line in result.stderr.splitlines()
                      if line.startswith('%Error:') and 'Exiting due to' not in line]
            if (result.returncode and len(errors) == 1 and str(probe) in errors[0] and
                    'RETIREMENT_LANES' in errors[0] and "Can't find definition" in errors[0]):
                declares_lanes = False
                probe.write_text(source + 'endmodule\n')
                result = subprocess.run(command, capture_output=True, text=True)
        except OSError as error:
            raise ValueError(f'{package}: ISA derivation requires Verilator: {error}') from error
        if result.returncode:
            raise ValueError(f'{package}: cannot elaborate microarchitecture package:\n{result.stderr}')
        netlist = ET.parse(xml).getroot().find('netlist')
        values = {node.get('name'): node.find('const').get('name')
                  for node in netlist.findall('module/var')
                  if node.get('name', '').startswith('PRISM_') and node.find('const') is not None}
        try:
            march = json.loads(values['PRISM_MARCH'])
            custom = json.loads(values['PRISM_CUSTOM']).split()
            mask = re.fullmatch(r"26'[hs]?([0-9a-fA-F]+)", values['PRISM_EXTENSIONS'])
            extensions = int(mask[1], 16)
        except (KeyError, TypeError, ValueError) as error:
            raise ValueError(f'{package}: ISA constants must elaborate to a string, a 26-bit mask and a string') from error
        reservation = None
        if declares_reservation:
            size = re.fullmatch(r"32'[hs]?h?([0-9a-fA-F]+)", values.get('PRISM_RESERVATION', ''))
            if not size:
                raise ValueError(f'{package}: RESERVATION_BYTES must elaborate to a 32-bit integer')
            reservation = int(size[1], 16)
        lanes = 1
        if declares_lanes:
            count = re.fullmatch(r"32'[hs]?h?([0-9a-fA-F]+)", values.get('PRISM_LANES', ''))
            if not count or not 1 <= int(count[1], 16) < 2**31:
                raise ValueError(f'{package}: RETIREMENT_LANES must elaborate to a positive 32-bit integer')
            lanes = int(count[1], 16)
    try:
        native = implied_extensions(parse(march))
    except ValueError as error:
        raise ValueError(f'{package}: ISA_MARCH: {error}') from error
    # MISA also reports privilege modes and the presence of custom instructions.
    misa = set(native) | (set(privilege_modes) & {'s', 'u'})
    if custom or any(extension.startswith('x') for extension in native):
        misa.add('x')
    for bit, letter in enumerate(ascii_lowercase):
        if bool(extensions & (1 << bit)) != (letter in misa):
            raise ValueError(f'{package}: ISA_MARCH and ISA_EXTENSIONS disagree about {letter.upper()}')
    return march, extensions, custom, reservation, lanes


def resolve(core, component_root, include_dirs):
    """Derive executable extensions; preserve reviewed status and source references."""
    if not isinstance(core.get('uarch'), str):
        raise ValueError(f'{component_root}: core manifest requires uarch = "rtl/packages/core_uarch_pkg.vh"')
    # Benches and benchmarks read this flag to decide whether retirement records exist.
    if type(core.get('retirement_stream')) is not bool:
        raise ValueError(f'{component_root}: core manifest requires retirement_stream = true or false')
    package = (component_root / core['uarch']).resolve()
    candidates = {(Path(directory) / 'core_uarch_pkg.vh').resolve() for directory in include_dirs
                  if (Path(directory) / 'core_uarch_pkg.vh').is_file()}
    listed = {(component_root / filename).resolve() for filename in core.get('files', [])
              if Path(filename).name == 'core_uarch_pkg.vh'}
    if candidates != {package} or listed != {package}:
        raise ValueError(f'{component_root}: list exactly one core_uarch_pkg.vh in files and include_dirs; '
                         'the uarch path must resolve to that same package')
    from scripts.build.software import string_list, validate_compiler

    capabilities = dict(core['capabilities'])
    modes = capabilities.get('privilege_modes', [])
    string_list(modes, 'capabilities.privilege_modes')
    with tempfile.TemporaryDirectory(prefix='prism-core-config-') as directory:
        generated = Path(directory)
        (generated / 'core_config.vh').write_text(configuration(core, package))
        march, extensions, custom, reservation, lanes = evaluate(
            package, [generated, *include_dirs], privilege_modes=modes)
    declared = parse(march)
    base = 'rv32' + ''.join(letter for letter in declared if len(letter) == 1)
    native = list(implied_extensions((*declared, *custom)))
    requested = core.get('isa', march)
    capabilities.update(native_extensions=native, custom_extensions=custom,
                        compiler_march=requested, native_march=march, retirement_lanes=lanes)
    try:
        compiler = validate_compiler(capabilities, requested, capabilities.get('compiler_abi'))
    except ValueError as error:
        raise ValueError(f'{core["name"]}: isa = "{requested}": {error}. '
                         f'See the extension parameters in {package}') from error
    capabilities['compiler_abi'] = compiler['abi']
    if reservation is not None:
        capabilities['reservation_bytes'] = reservation
    return base, extensions, {**core, 'capabilities': capabilities}
