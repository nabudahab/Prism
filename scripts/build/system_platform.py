"""Bind a system to platform clocks, pads and constraint fragments.

Called by workflow.py system operations and system_boot.
Board/SystemLayout inputs produce a top-level SV adapter, XDC, operation Tcl
and provenance JSON. Rejects unrealizable clocks, pin conflicts, missing routes and
colliding board-top port and adapter declaration names."""
from dataclasses import asdict, dataclass
from fractions import Fraction
import hashlib
import json
import math
from pathlib import Path
import re

from scripts.build import manifests
from scripts.build.components import Components, IDENTIFIER, path_list, rtl_identifier
from scripts.build.manifests import write_changed
from scripts.build.platforms import load_platform, part_number, platform_path

ROOT = Path(__file__).resolve().parents[2]


@dataclass(frozen=True)
class ClockSource:
    """Requested clock frequency in MHz; the platform resolves hardware divisors."""
    domain: str
    mhz: int | float


@dataclass(frozen=True)
class Pin:
    """Map width logical bits from source_bit onto a physical slice at bit."""
    resource: str
    input: str | None = None
    output: str | None = None
    enable: str | None = None
    bit: int = 0
    source_bit: int = 0
    width: int | None = None
    drive_low: str | None = None


@dataclass(frozen=True)
class SPI:
    """External return-delay budget and firmware's minimum DIVIDER for one controller."""
    soc: str
    peripheral: str
    min_divider: int = 1
    input_delay_ns: int | float = 0


@dataclass(frozen=True)
class ADC:
    """Bind one installed sample consumer to the platform's analog resource."""
    resource: str
    soc: str
    peripheral: str


@dataclass(frozen=True)
class ControllerClock:
    hz: int


@dataclass(frozen=True)
class MemoryBinding:
    soc: str
    controller: str


@dataclass(frozen=True)
class Board:
    """Platform, exact clock requests and physical pin bindings for one system."""
    platform: str
    clocks: tuple[ClockSource, ...]
    pins: tuple[Pin, ...] = ()
    spi: tuple[SPI, ...] = ()
    adc: ADC | None = None
    memory: MemoryBinding | None = None


def _peripheral(layout, soc, name):
    if soc not in layout.layouts:
        raise ValueError(f'{soc}: unknown board peripheral SoC')
    device = next((item for item in layout.layouts[soc].peripherals if item['name'] == name), None)
    if device is None:
        raise ValueError(f'{soc}.{name}: board binding requires an installed peripheral')
    return device


def _spi_ports(layout, timing):
    device = _peripheral(layout, timing.soc, timing.peripheral)
    ports = device['data'].get('spi_timing', {})
    bidirectional = {'bidirectional_input', 'bidirectional_output', 'bidirectional_enable'}
    if (not {'clock_port', 'return_port'} <= ports.keys() or
            (ports.keys() & bidirectional and not bidirectional <= ports.keys()) or
            any(not rtl_identifier(port) or port not in device['connections'] for port in ports.values())):
        raise ValueError(f'{timing.soc}.{timing.peripheral}: board SPI requires a declared spi_timing port group')
    return {role: device['connections'][port] for role, port in ports.items()}


def spi_input(layout, board, soc, port):
    """Return the timing record for a reviewed SPI input, using component port identities."""
    if board is None:
        return None
    for timing in board.spi:
        if timing.soc != soc:
            continue
        ports = _spi_ports(layout, timing)
        if port in (ports['return_port'], ports.get('bidirectional_input')):
            return timing
    return None


def adc_routes(layout, board):
    """Resolve the coherent ADC bundle before SystemLayout checks ordinary routes."""
    if board is None or board.adc is None:
        return [], []
    from scripts.build.system import IO, Route
    adc = board.adc
    device = _peripheral(layout, adc.soc, adc.peripheral)
    if device['data'].get('interfaces', {}).get('sample') != 'prism_adc_sample_v1':
        raise ValueError(f'{adc.soc}.{adc.peripheral}: board adapter requires prism_adc_sample_v1')
    domain = layout.instances[adc.soc].peripheral_clock
    ports = layout.layouts[adc.soc].assembly['peripheral_ports']
    signals, routes = [], []
    for name, direction, width in (('adc_sample', 'input', 16), ('adc_sample_channel', 'input', 5),
                                   ('adc_sample_valid', 'input', 1), ('adc_enable', 'output', 1),
                                   ('adc_channel_select', 'output', 5)):
        port = device['connections'].get(name)
        if port not in ports or (ports[port]['direction'], ports[port]['width']) != (direction, width):
            raise ValueError(f'{adc.soc}.{adc.peripheral}: incompatible ADC bundle port {name}')
        signal = f'board_adc_{name}'
        signals.append(IO(signal, direction, width, domain))
        routes.append(Route(signal, adc.soc, port))
    return signals, routes


def _clock_alternatives(domain, mhz, clock):
    vco_mhz = clock['vco_hz'] / 1000000
    choices = [clock['input_hz'] / 1000000,
               *(vco_mhz / n for n in range(clock['min_divider'], clock['max_divider'] + 1))]
    lower = [value for value in choices if value < mhz]
    higher = [value for value in choices if value > mhz]
    alternatives = []
    for label, values, choose in (('lower', lower, max), ('higher', higher, min)):
        if values:
            value = choose(values)
            alternatives.append(f'{label}: {value:.15g} MHz ({domain} = {value:.15g} in [clocks])')
    return '; '.join(alternatives) + '. No synthesis was run; these are clock-generator choices, not timing results.'


def clock_resources(platform):
    """Validate the platform's static clock adapter parameters."""
    clock = platform.get('system_clock', {})
    names = ('input_port', 'reset_port', 'primitive', 'buffer')
    counts = ('input_hz', 'vco_hz', 'input_divider', 'max_generated_domains', 'min_divider',
              'max_divider', 'output_count')
    vco_range = clock.get('vco_range_hz', [])
    inverted = clock.get('inverted_output_count')
    uncertainty = clock.get('uncertainty_ns')
    if (any(not rtl_identifier(clock.get(key)) for key in names) or
            any(type(clock.get(key)) is not int or clock[key] <= 0 for key in counts) or
            not isinstance(vco_range, list) or len(vco_range) != 2 or
            any(type(hz) is not int or hz <= 0 for hz in vco_range) or
            not vco_range[0] <= clock['vco_hz'] <= vco_range[1] or
            not clock['min_divider'] <= clock['max_divider'] or
            not clock['max_generated_domains'] <= clock['output_count'] or
            type(inverted) is not int or not 0 <= inverted <= clock['output_count'] or
            not isinstance(uncertainty, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+)?', uncertainty)):
        raise ValueError('Platform requires valid system_clock pads, primitives, limits and uncertainty')
    limits = clock.get('feedback_multiplier_range', [])
    step = clock.get('feedback_multiplier_step')
    multiplier = Fraction(clock['vco_hz'] * clock['input_divider'], clock['input_hz'])
    if (not isinstance(limits, list) or len(limits) != 2 or
            not all(manifests.positive_number(value) for value in limits) or
            not manifests.positive_number(step) or not limits[0] <= multiplier <= limits[1] or
            (multiplier / Fraction(str(step))).denominator != 1):
        raise ValueError('Platform VCO requires a realizable feedback multiplier within its declared limits')
    return clock


def clock_hz(clock, divider):
    """Return the clock's integer frequency in Hz for the boot service."""
    if isinstance(divider, ControllerClock):
        return divider.hz
    return clock['input_hz'] if divider is None else clock['vco_hz'] // divider


def _check_peripheral_clock(owner, requirement, clock, divider):
    if requirement is None:
        return
    minimum, maximum = requirement.get('min_hz'), requirement.get('max_hz')
    if any(type(hz) is not int or hz <= 0 for hz in (minimum, maximum)) or minimum > maximum:
        raise ValueError(f'{owner}: peripheral_clock must declare an ordered positive min_hz and max_hz')
    if isinstance(divider, ControllerClock):
        numerator, denominator = divider.hz, 1
    else:
        numerator, denominator = ((clock['input_hz'], 1) if divider is None else (clock['vco_hz'], divider))
    if not minimum * denominator <= numerator <= maximum * denominator:
        bounds = str(minimum) if minimum == maximum else f'{minimum}..{maximum}'
        raise ValueError(f'{owner}: requires a peripheral clock of {bounds} Hz')


def _adc_adapter(resource):
    adapter = resource.get('adapter')
    if not adapter or resource['directions'] != ['input']:
        raise ValueError('board.adc requires a platform ADC adapter resource')
    components = Components()
    component = components.load(adapter)
    pins = component.get('adapter_pins', {})
    pads, grounded = pins.get('pad_ports', []), pins.get('grounded_ports', [])
    if (component.get('interfaces', {}).get('sample') != 'prism_adc_sample_v1' or
            not isinstance(pads, list) or len(pads) != resource['width'] or not isinstance(grounded, list) or
            any(not rtl_identifier(port) or component.get('ports', {}).get(port) != {'direction': 'input', 'width': 1}
                for port in [*pads, *grounded]) or len(set(pads + grounded)) != len(pads + grounded)):
        raise ValueError(f'{adapter}: ADC adapter requires one-bit pad and ground ports')
    return components, component


def _tcl(value):
    # Paths enter literal Tcl words, never executable substitutions.
    value = str(value)
    if any(character in value for character in '{}\n\r'):
        raise ValueError(f'Path cannot be represented as a literal Tcl word: {value!r}')
    return '{' + value + '}'


def _slice(name, offset, width, total):
    if total == 1:
        return name
    if width == 1:
        return f'{name}[{offset}]'
    return f'{name}[{offset + width - 1}:{offset}]'


def _physical_resources(data):
    resources = data.get('resources', {})
    ports = set()
    for name, resource in resources.items():
        # The port becomes a board-top port, so it must be a non-keyword identifier.
        if not IDENTIFIER.fullmatch(name) or not rtl_identifier(resource.get('port')):
            raise ValueError(f'{name!r}: physical resources require identifier names and '
                             'non-keyword RTL identifier ports')
        if resource['port'] in ports:
            raise ValueError(f'{name}: physical port declared more than once')
        ports.add(resource['port'])
        if type(resource.get('width')) is not int or resource['width'] < 1:
            raise ValueError(f'{name}: invalid physical width')
        directions = set(resource.get('directions', []))
        if not directions or not directions <= {'input', 'output', 'enable'}:
            raise ValueError(f'{name}: invalid physical directions')
        if 'enable' in directions and not {'input', 'output'} <= directions:
            raise ValueError(f'{name}: output enable requires a bidirectional pad')
    return resources


def _spi_signal(layout, board, signal):
    destinations = [(soc, port) for (soc, port), target in layout.connections.items() if target == signal]
    return bool(destinations) and all(spi_input(layout, board, soc, port) for soc, port in destinations)


def _spi_bindings(layout, board, links):
    """Pair timed return pads with their controller's physically routed SCK."""
    result = []
    owners = set()
    for timing in board.spi:
        owner = (timing.soc, timing.peripheral)
        if owner in owners:
            raise ValueError('Duplicate board.spi controller timing')
        owners.add(owner)
        if type(timing.min_divider) is not int or not 1 <= timing.min_divider <= 0xffffffff:
            raise ValueError('board.spi min_divider must be an integer in 1..4294967295')
        if (type(timing.input_delay_ns) not in (int, float) or
                (type(timing.input_delay_ns) is float and not math.isfinite(timing.input_delay_ns)) or
                timing.input_delay_ns < 0):
            raise ValueError('board.spi input_delay_ns must be finite and nonnegative')
        ports = _spi_ports(layout, timing)
        domain = layout.instances[timing.soc].peripheral_clock
        mhz = next(clock.mhz for clock in board.clocks if clock.domain == domain)
        if timing.input_delay_ns >= (1000 / mhz) * timing.min_divider:
            raise ValueError('board.spi input_delay_ns must fit inside an SCK half-period')
        signals = {name: layout.connections.get((timing.soc, port))
                   for name, port in ports.items()}
        clocks = [(pin, resource, width) for pin, resource, width in links
                  if signals['clock_port'] is not None and pin.output == signals['clock_port']]
        returns = [(pin, resource, width) for pin, resource, width in links
                   if pin.input is not None and pin.input in (signals['return_port'], signals.get('bidirectional_input'))]
        if len(clocks) != 1 or clocks[0][0].enable or clocks[0][2] != 1 or not returns:
            raise ValueError(f'{timing.soc}.{timing.peripheral}: SPI timing requires one driven SCK and returning inputs')
        for pin, _, _ in returns:
            if pin.input == signals.get('bidirectional_input') and (
                    not pin.output or not pin.enable or pin.output != signals['bidirectional_output'] or
                    pin.enable != signals['bidirectional_enable']):
                raise ValueError('QSPI inputs require the same controller output and enable on each pad')
            destinations = [(soc, port) for (soc, port), signal in layout.connections.items() if signal == pin.input]
            if any(spi_input(layout, board, soc, port) != timing for soc, port in destinations):
                raise ValueError('SPI return inputs require one controller timing contract')
        result.append((timing, clocks[0], returns))
    return result


def _sample_names(layout, board, links):
    """Name the level sampler of each clocked input link, keyed by its index in links.

    A sliced input's sampler takes a name distinct from every whole-vector IO name.
    """
    names = {}
    taken = set(layout.io)
    for index, (pin, _, width) in enumerate(links):
        if not pin.input or layout.io[pin.input].clock is None or _spi_signal(layout, board, pin.input):
            continue
        io = layout.io[pin.input]
        sample = pin.input if width == io.width else f'{pin.input}_{pin.source_bit}'
        if width != io.width:
            while sample in taken:
                sample += '_slice'
            taken.add(sample)
        names[index] = sample
    return names


def _board_scope_names(clock, layout, board, bindings, generated, selected_resources, links, spi_bindings):
    """Ports and declarations that share the prism_system_fpga scope, as render_board emits them."""
    names = [clock['input_port'], clock['reset_port'], 'locked', 'reset_ready', 'system_i']
    names += [resource['port'] for resource in selected_resources.values()]
    if generated:
        names += ['feedback_raw', 'feedback', 'clock_raw', 'feedback_buffer', 'clock_manager']
    for name, divider in bindings.items():
        names += [f'domain_{name}_clk', f'domain_{name}_n_rst', f'domain_{name}_release']
        if name in generated:
            names.append(f'clock_buffer_{name}')
    names += [f'{name}_cold_release' for name in getattr(layout, 'uart_bridges', {})]
    names += ['io_' + name for name in layout.io]
    names += [f'open_drain_{index}_{bit}' for index, (pin, _, width) in enumerate(links)
              if pin.drive_low for bit in range(width)]
    names += [f'pad_input_{index}' for index, (pin, _, _) in enumerate(links) if pin.drive_low]
    names += [f'spi_clock_{index}' for index in range(len(spi_bindings))]
    if any(resource.get('adapter') for resource in selected_resources.values()):
        names.append('adc_adapter')
    for sample in _sample_names(layout, board, links).values():
        names += [f'sample_{sample}_meta', f'sample_{sample}_sync']
    return names


def memory_controller(layout, board, platform, clock):
    """Validate the physical controller against the selected SoC RAM and clock."""
    external = {name for name, soc in layout.layouts.items() if getattr(soc, 'external_memory', False)}
    binding = board.memory
    if binding is None:
        if external:
            raise ValueError('External RAM requires a board.memory controller')
        return None
    if {binding.soc} != external:
        raise ValueError('board.memory must bind the SoC with the external RAM port')
    path = Path(binding.controller)
    components = Components()
    data = components.load(path)
    settings = data.get('memory_controller', {})
    target = layout.layouts[binding.soc]
    if (data.get('part') != platform['part'] or
            data.get('interfaces', {}).get('memory') != target.soc_components['ram'][2]['interfaces']['memory']):
        raise ValueError(f'{path}: controller part or memory interface mismatch')
    if any(type(settings.get(key)) is not int or settings[key] <= 0
           for key in ('input_hz', 'user_hz', 'capacity_bytes')):
        raise ValueError(f'{path}: controller requires positive clock rates and capacity')
    domain = layout.instances[binding.soc].clock
    rates = {source.domain: source.mhz * 1000000 for source in board.clocks
             if type(source.mhz) in (int, float)}
    # Board rates are in MHz; tolerate representation error in the conversion to Hz.
    if (clock['input_hz'] != settings['input_hz'] or domain not in rates or
            not math.isclose(rates[domain], settings['user_hz'], rel_tol=1e-12, abs_tol=0)):
        raise ValueError(f'{path}: controller reference or user clock mismatch')
    if target.memory['ram_bytes'] > settings['capacity_bytes']:
        raise ValueError(f'{path}: installed RAM exceeds controller capacity')
    pads = data.get('pads', {})
    if not pads or any(not rtl_identifier(name) or pad.get('direction') not in ('input', 'output', 'inout')
                       or type(pad.get('width')) is not int or pad['width'] < 1 for name, pad in pads.items()):
        raise ValueError(f'{path}: invalid controller pad declarations')
    constraints = path_list(settings, 'constraints', path)
    if (not constraints and not settings.get('generate_ip')) or not all(
            (path.parent / name).is_file() for name in constraints):
        raise ValueError(f'{path}: controller requires pad constraints')
    path_list(settings, 'init_files', path)
    primitives = settings.get('exclusive_primitives', [])
    if not isinstance(primitives, list) or not all(isinstance(name, str) and name for name in primitives):
        raise ValueError(f'{path}: exclusive_primitives must be an array of nonempty primitive names')
    components.entry(path, 'adapter')
    return components, data


def bind_board(layout, board):
    """Validate a board declaration against the platform manifest and system IO.

    system_boot.prepare calls this before compiling boot services, and
    render_board before emitting the adapter. Returns (manifest path, part,
    {domain: VCO divider}, domains that need an MMCM output, selected resources,
    [(pin, resource, width)], constraint fragment paths, driven (port, bit) set).
    """
    manifest = platform_path(board.platform)
    data, platform_files = load_platform(manifest)
    clock = clock_resources(data)
    part = part_number(data)
    controller = memory_controller(layout, board, data, clock)
    bindings = {}
    for source in board.clocks:
        if source.domain not in layout.clocks or source.domain in bindings:
            raise ValueError(f'{source.domain}: unknown or duplicate clock-domain binding')
        if type(source.mhz) not in (int, float) or (type(source.mhz) is float and not math.isfinite(source.mhz)) or source.mhz <= 0:
            raise ValueError(f'{source.domain}: requested MHz must be a finite positive number')
        if controller and source.domain == layout.instances[board.memory.soc].clock:
            bindings[source.domain] = ControllerClock(controller[1]['memory_controller']['user_hz'])
            continue
        if source.mhz == clock['input_hz'] / 1000000:
            bindings[source.domain] = None
            continue
        vco_mhz = clock['vco_hz'] / 1000000
        minimum = vco_mhz / clock['max_divider']
        maximum = vco_mhz / clock['min_divider']
        if not minimum <= source.mhz <= maximum:
            raise ValueError(f'{source.domain}: requested {source.mhz} MHz is outside the supported '
                             f'{minimum:g}..{maximum:g} MHz range; '
                             + _clock_alternatives(source.domain, source.mhz, clock))
        # Tolerate floating-point representation error when matching an exact divider.
        divider = round(vco_mhz / source.mhz)
        if not math.isclose(source.mhz, vco_mhz / divider, rel_tol=1e-12, abs_tol=0):
            raise ValueError(f'{source.domain}: requested {source.mhz} MHz cannot be generated exactly; '
                             f"this platform requires {vco_mhz:g} / N MHz for integer N in "
                             f"{clock['min_divider']}..{clock['max_divider']}; "
                             + _clock_alternatives(source.domain, source.mhz, clock))
        bindings[source.domain] = divider
    if set(bindings) != set(layout.clocks):
        raise ValueError('Every system clock domain requires exactly one board binding')
    generated = [name for name, divider in bindings.items() if isinstance(divider, int)]
    if len(generated) > clock['max_generated_domains']:
        raise ValueError(f"Platform supports at most {clock['max_generated_domains']} generated clock domains; "
                         'SoC count is independent')
    requirements = peripheral_clock_requirements(layout)
    for domain, owner, requirement in requirements:
        _check_peripheral_clock(owner, requirement, clock, bindings[domain])
    resources = _physical_resources(data)
    mapped_inputs, mapped_outputs, driven = set(), set(), set()
    selected_resources = {}
    if board.adc:
        resource = resources.get(board.adc.resource, {})
        _, component = _adc_adapter(resource)
        if controller and component.get('capabilities', {}).get('primitive') in controller[1]['memory_controller'].get('exclusive_primitives', []):
            raise ValueError('Board adapters require the same exclusive primitive')
        domain = layout.instances[board.adc.soc].peripheral_clock
        _check_peripheral_clock(resource['adapter'], component.get('peripheral_clock'), clock, bindings[domain])
        selected_resources[board.adc.resource] = resource
        signals, _ = adc_routes(layout, board)
        mapped_inputs.update((io.name, bit) for io in signals if io.direction == 'input' for bit in range(io.width))
        mapped_outputs.update(io.name for io in signals if io.direction == 'output')
    links = []
    for pin in board.pins:
        if pin.resource not in resources:
            raise ValueError(f'{pin.resource}: physical resource is unavailable')
        resource = resources[pin.resource]
        if resource.get('adapter'):
            raise ValueError(f'{pin.resource}: analog resource requires board.adc')
        selected_resources[pin.resource] = resource
        if type(pin.bit) is not int or pin.bit < 0:
            raise ValueError(f'{pin.resource}: bit offset must be a nonnegative integer')
        if type(pin.source_bit) is not int or pin.source_bit < 0:
            raise ValueError(f'{pin.resource}: source_bit must be a nonnegative integer')
        if pin.width is not None and (type(pin.width) is not int or pin.width <= 0):
            raise ValueError(f'{pin.resource}: width must be a positive integer')
        if not pin.input and not pin.output and not pin.drive_low:
            raise ValueError(f'{pin.resource}: connect an input or output')
        if pin.drive_low and (not pin.input or pin.output or pin.enable or 'enable' not in resource['directions']):
            raise ValueError(f'{pin.resource}: drive_low requires pad input and a bidirectional resource, without output/enable')
        if pin.enable and not pin.output:
            raise ValueError(f'{pin.resource}: output enable requires an output')
        widths = set()
        for kind, signal in (('input', pin.input), ('output', pin.output), ('enable', pin.enable), ('drive_low', pin.drive_low)):
            if signal is None:
                continue
            if ('enable' if kind == 'drive_low' else kind) not in resource['directions']:
                raise ValueError(f'{pin.resource}: {kind} is unsupported; supported directions: '
                                 + ', '.join(resource['directions']))
            if signal not in layout.io:
                raise ValueError(f'{signal}: system IO is unavailable')
            io = layout.io[signal]
            expected = 'input' if kind == 'input' else 'output'
            if io.direction != expected:
                raise ValueError(f'{signal}: wrong system IO direction for {kind}')
            widths.add(io.width)
            if kind == 'input':
                width = pin.width if pin.width is not None else io.width - pin.source_bit
                claims = {(signal, bit) for bit in range(pin.source_bit, pin.source_bit + width)}
                if claims & mapped_inputs:
                    raise ValueError(f'{signal}: multiple physical input drivers')
                mapped_inputs |= claims
                destinations = [(soc, port) for (soc, port), target in layout.connections.items() if target == signal]
                bridge_input = any(record['spec'].rx == signal for record in getattr(layout, 'uart_bridges', {}).values())
                if not bridge_input and (not destinations or any(
                        not layout.layouts[soc].assembly['peripheral_ports'][port].get('asynchronous_input', False) and
                        spi_input(layout, board, soc, port) is None for soc, port in destinations)):
                    raise ValueError(f'{signal}: physical input needs a reviewed asynchronous-input adapter or board.spi timing')
            else:
                mapped_outputs.add(signal)
        if len(widths) != 1:
            raise ValueError(f'{pin.resource}: input, output and enable widths must agree')
        signal_width = widths.pop()
        width = pin.width if pin.width is not None else signal_width - pin.source_bit
        if width <= 0 or pin.source_bit + width > signal_width:
            raise ValueError(f'{pin.resource}: logical slice exceeds signal width')
        if pin.bit + width > resource['width']:
            raise ValueError(f'{pin.resource}: physical slice exceeds resource width')
        if pin.output or pin.drive_low:
            claims = {(resource['port'], bit) for bit in range(pin.bit, pin.bit + width)}
            if claims & driven:
                raise ValueError(f'{pin.resource}: overlapping physical output drivers')
            driven |= claims
            if pin.enable and layout.io[pin.output].clock != layout.io[pin.enable].clock:
                raise ValueError(f'{pin.resource}: output and enable require the same clock domain')
            if pin.drive_low and layout.io[pin.input].clock not in (None, layout.io[pin.drive_low].clock):
                raise ValueError(f'{pin.resource}: open-drain input and drive require the same clock domain')
        links.append((pin, resource, width))
    spi_bindings = _spi_bindings(layout, board, links)
    if mapped_inputs != {(name, bit) for name, io in layout.io.items() if io.direction == 'input' for bit in range(io.width)} or mapped_outputs != {name for name, io in layout.io.items() if io.direction == 'output'}:
        raise ValueError('Every declared system IO must be connected to a physical resource')
    names = _board_scope_names(clock, layout, board, bindings, generated, selected_resources, links, spi_bindings)
    if controller:
        names += ['storage_controller', 'storage_ready', *controller[1]['pads']]
        names += [f'storage_{pin}' for pin in layout.layouts[board.memory.soc].memory_ports]
    repeated = sorted({name for name in names if names.count(name) > 1})
    if repeated:
        raise ValueError('Board adapter names collide: ' + ', '.join(repeated) +
                         '; rename the physical port, clock domain, I/O or UART bridge that produces them')

    # A fragment must sit in the directory of a platform manifest in the extends chain.
    owners = [path.parent for path in platform_files]
    constraints = []
    for owner in [clock, *selected_resources.values()]:
        if not owner.get('constraints'):
            raise ValueError('Platform clock/resource requires a constraint fragment')
        for absolute in owner['constraints']:
            path = Path(absolute)
            if not path.is_file() or not any(path.is_relative_to(directory) for directory in owners):
                raise ValueError(f'Missing or external platform constraint fragment: {path}')
            if path not in constraints:
                constraints.append(path)
    if controller:
        constraints += [(Path(board.memory.controller).parent / filename).resolve()
                        for filename in controller[1]['memory_controller'].get('constraints', [])]
    return manifest, part, bindings, generated, selected_resources, links, constraints, driven


def peripheral_clock_requirements(layout):
    """Yield component clock requirements paired with the domains driving them."""
    for soc in layout.instances.values():
        for device in layout.layouts[soc.name].peripherals:
            yield soc.peripheral_clock, f"{soc.name}.{device['name']}", device['data'].get('peripheral_clock')
    for name, record in getattr(layout, 'uart_bridges', {}).items():
        yield record['clock'], name, record['clock_requirement']


def clock_endpoint(clock, domain, divider, *, quiet=False):
    """Return the Vivado selector for the domain's reference port or buffer output."""
    if isinstance(divider, ControllerClock):
        return 'get_nets ' + ('-quiet ' if quiet else '') + _tcl(f'domain_{domain}_clk')
    if divider is None:
        return 'get_ports ' + clock['input_port']
    return 'get_pins ' + ('-quiet ' if quiet else '') + _tcl(f'clock_buffer_{domain}/O')


def clock_uncertainty(clock, bindings, forwarded):
    """Apply the platform margin to the clocks it owns and the external RAM user clock."""
    command = f"set_clock_uncertainty {clock['uncertainty_ns']}"
    if not any(isinstance(divider, ControllerClock) for divider in bindings.values()):
        return [command + ' [get_clocks *]']
    # The controller's scoped constraints govern its internal PHY clocks.
    endpoints = [f"get_ports {clock['input_port']}"]
    endpoints.extend(clock_endpoint(clock, name, divider) for name, divider in bindings.items())
    lines = [f'{command} [get_clocks -of_objects [{endpoint}]]' for endpoint in dict.fromkeys(endpoints)]
    lines.extend(f'{command} [get_clocks board_spi_{index}]' for index in range(forwarded))
    return lines


def controller_ip_inputs(manifest):
    """Resolve the controller's IP script and every input hashed for bitstream reuse."""
    config = Components().load(manifest)['memory_controller']
    inputs = path_list(config, 'ip_inputs', manifest)
    script = config.get('generate_ip')
    if script is None and not inputs:
        return []
    if not isinstance(script, str) or not script:
        raise ValueError(f'{manifest}: generated IP requires a generate_ip script')
    paths = [(manifest.parent / item).resolve() for item in (script, *inputs)]
    for path in paths:
        if not path.is_file():
            raise ValueError(f'{manifest}: missing IP generation input {path}')
    return paths


def render_board(layout, board, *, stage='synth', goal='fmax'):
    """Write the board adapter, flattened XDC, Vivado Tcl and provenance for a synthesis layout.

    Files go to <layout.generated>/board/; returns their paths and the top name.
    synthesize.tcl writes post_synth.dcp beside itself, with goal's
    synth_design options from scripts/vivado/strategies.toml. For the implement
    and bitstream stages, 'tcl' is a script that places and routes that
    checkpoint with one strategy and asserts timing, writing timing_miss.txt
    only for a confirmed miss. It takes the arguments threads, attempt
    directory and strategy file. For the bitstream stage, 'bitstream_tcl'
    takes the arguments threads, routed checkpoint and bitstream path and
    writes that bitstream.
    'synthesis_inputs' lists the files that determine the synthesized
    checkpoint.
    """
    if stage not in ('synth', 'implement', 'bitstream'):
        raise ValueError('Board operation must be synth, implement or bitstream')
    from scripts.build.implementation import TABLE, synth_options
    if layout.generated.name != 'synth':
        raise ValueError('Board generation requires SystemLayout(synthesis=True), without application images')
    provenance = json.loads((layout.generated / 'manifest.json').read_text())
    if any(soc.get('images') for soc in provenance['socs']):
        raise ValueError('Board synthesis does not accept application images')
    manifest, part, bindings, generated, selected_resources, links, constraints, driven = bind_board(layout, board)
    platform, _ = load_platform(manifest)
    clock = clock_resources(platform)
    input_port, reset_port = clock['input_port'], clock['reset_port']
    spi_bindings = _spi_bindings(layout, board, links)
    spi_clocks = {record[1][0].output: index for index, record in enumerate(spi_bindings)}
    output = layout.generated / 'board'
    # Each operation keeps its Tcl so validation preserves built inputs. route
    # and bitstream share one implementation script, so they share attempts.
    script_name = 'synthesize.tcl' if stage == 'synth' else 'implement.tcl'
    source, xdc, synthesis_tcl, tcl, bitstream_tcl = [
        output / name for name in ('prism_system_fpga.sv', 'board.xdc', 'synthesize.tcl', script_name,
                                   'bitstream.tcl')]
    # Physical top ports come from selected resources; bidirectional banks become inouts.
    declarations = [f'input wire {input_port}, {reset_port}']
    for resource in selected_resources.values():
        directions = set(resource['directions'])
        direction = 'inout' if {'input', 'output'} <= directions else ('input' if 'input' in directions else 'output')
        width = f"[{resource['width'] - 1}:0] " if resource['width'] > 1 else ''
        declarations.append(f"{direction} wire {width}{resource['port']}")
    body = ['// Static clock domains; reset assertion is coordinated across CPU and peripherals.',
            'wire locked;', f'wire reset_ready = {reset_port} && locked;']
    controller = memory_controller(layout, board, platform, clock)
    memory_domain = layout.instances[board.memory.soc].clock if controller else None
    if controller:
        body = ['wire locked;', 'wire storage_ready;',
                f'wire reset_ready = {reset_port} && locked && storage_ready;']
    # The static adapter uses the MMCM port contract. CLKOUT0 takes a real
    # divider literal and the other outputs take integer literals.
    if generated:
        period = 1_000_000_000 / clock['input_hz']
        multiplier = clock['vco_hz'] * clock['input_divider'] / clock['input_hz']
        parameters = [f'.CLKIN1_PERIOD({period})', f".DIVCLK_DIVIDE({clock['input_divider']})",
                      f'.CLKFBOUT_MULT_F({multiplier})', '.STARTUP_WAIT("FALSE")']
        for index, name in enumerate(generated):
            parameter = f'CLKOUT{index}_DIVIDE' + ('_F' if index == 0 else '')
            value = f'{bindings[name]}.0' if index == 0 else str(bindings[name])
            parameters.append(f'.{parameter}({value})')
        body += ['wire feedback_raw, feedback;', f'wire [{len(generated) - 1}:0] clock_raw;',
                 f"{clock['buffer']} feedback_buffer(.I(feedback_raw), .O(feedback));"]
        ports = [f'.CLKIN1({input_port})', '.CLKFBIN(feedback)', '.CLKFBOUT(feedback_raw)', '.CLKFBOUTB()',
                 '.LOCKED(locked)', ".PWRDWN(1'b0)", f'.RST(!{reset_port})']
        for index in range(clock['output_count']):
            ports.append(f'.CLKOUT{index}(' + (f'clock_raw[{index}]' if index < len(generated) else '') + ')')
        ports += [f'.CLKOUT{index}B()' for index in range(clock['inverted_output_count'])]
        body.append(clock['primitive'] + ' #(\n    ' + ',\n    '.join(parameters) +
                    '\n) clock_manager(\n    ' + ',\n    '.join(ports) + '\n);')
    else:
        body.append("assign locked = 1'b1;")
    system_ports = []
    # Reset assertion follows button/lock; each domain releases after three local edges.
    for name, divider in bindings.items():
        signal = f'domain_{name}'
        clock_attribute = '(* KEEP = "TRUE" *) ' if name == memory_domain else ''
        body += [f'{clock_attribute}wire {signal}_clk;', f'wire {signal}_n_rst;',
                 f'(* ASYNC_REG = "TRUE" *) logic [2:0] {signal}_release = 0;',
                 f'always_ff @(posedge {signal}_clk or negedge reset_ready)',
                 f"    if (!reset_ready) {signal}_release <= 0;",
                 f"    else {signal}_release <= {{{signal}_release[1:0], 1'b1}};",
                 f'assign {signal}_n_rst = {signal}_release[2];']
        if divider is None:
            body.append(f'assign {signal}_clk = {input_port};')
        elif name in generated:
            body.append(f"{clock['buffer']} clock_buffer_{name}(.I(clock_raw[{generated.index(name)}]), .O({signal}_clk));")
        system_ports += [f'.{name}_clk({signal}_clk)', f'.{name}_n_rst({signal}_n_rst)']
    # Cold validity reset is configuration/power-on state in the bridge domain
    # and stays released during application reset.
    for name, record in getattr(layout, 'uart_bridges', {}).items():
        body += [f'logic [2:0] {name}_cold_release = 0;',
                 f'always_ff @(posedge domain_{record["clock"]}_clk)',
                 f"    {name}_cold_release <= {{{name}_cold_release[1:0], 1'b1}};"]
        system_ports.append(f'.{name}_cold_n_rst({name}_cold_release[2])')
    for name, io in layout.io.items():
        width = f'[{io.width - 1}:0] ' if io.width > 1 else ''
        body.append(f'wire {width}io_{name};')
        system_ports.append(f'.{name}(io_{name})')
    adapter_sources, adapter_manifests = [], []
    if board.adc:
        resource = selected_resources[board.adc.resource]
        adapter_path = Path(resource['adapter'])
        components, adapter = _adc_adapter(resource)
        adapter_sources = components.sources(adapter_path, 'adapter')
        adapter_manifests = components.order
        top = components.entry(adapter_path, 'adapter')['top']
        domain = layout.instances[board.adc.soc].peripheral_clock
        ports = [f'.clk(domain_{domain}_clk)', f'.n_rst(domain_{domain}_n_rst)']
        pins = adapter['adapter_pins']
        ports += [f".{pin}(1'b0)" for pin in pins.get('grounded_ports', [])]
        ports += [f".{pin}({_slice(resource['port'], bit, 1, resource['width'])})"
                  for bit, pin in enumerate(pins['pad_ports'])]
        signals, _ = adc_routes(layout, board)
        ports += [f'.{io.name.removeprefix("board_adc_")}(io_{io.name})' for io in signals]
        body.append(f'{top} adc_adapter(\n    ' + ',\n    '.join(ports) + '\n);')
    if controller:
        components, data = controller
        path = Path(board.memory.controller)
        adapter_sources.extend(components.sources(path, 'adapter'))
        adapter_manifests.extend([*components.order, *components.inherited_files])
        ports = [f'.ref_clk({input_port})', ".cold_n_rst(1'b1)",
                 f'.mem_clk(domain_{memory_domain}_clk)', '.mem_ready(storage_ready)']
        for name, port in layout.layouts[board.memory.soc].memory_ports.items():
            width = f"[{port['width'] - 1}:0] " if port['width'] > 1 else ''
            body.append(f'wire {width}storage_{name};')
            system_ports.append(f'.{board.memory.soc}_{name}(storage_{name})')
            ports.append(f'.{name}(storage_{name})')
        for name, pad in data['pads'].items():
            width = f"[{pad['width'] - 1}:0] " if pad['width'] > 1 else ''
            declarations.append(f"{pad['direction']} wire {width}{name}")
            ports.append(f'.{name}({name})')
        top = components.entry(path, 'adapter')['top']
        body.append(f'{top} storage_controller(\n    ' + ',\n    '.join(ports) + '\n);')
    # Inputs use direct peripheral synchronization or a shared domain level sampler.
    # Bidirectional output pads release during reset and follow per-bit enables.
    buffers = platform.get('pin_buffers', {})
    samples = _sample_names(layout, board, links)
    for index, (pin, resource, width) in enumerate(links):
        physical = _slice(resource['port'], pin.bit, width, resource['width'])
        if pin.drive_low:
            iobuf = buffers.get('bidirectional')
            if not rtl_identifier(iobuf):
                raise ValueError('Open-drain pins require a platform bidirectional pin buffer')
            vector = f'[{width - 1}:0] ' if width > 1 else ''
            body.append(f'wire {vector}pad_input_{index};')
            for bit in range(width):
                pad = _slice(resource['port'], pin.bit + bit, 1, resource['width'])
                low = _slice('io_' + pin.drive_low, pin.source_bit + bit, 1, layout.io[pin.drive_low].width)
                sample = _slice(f'pad_input_{index}', bit, 1, width)
                body += ['// The controller state releases T during reset and when idle.',
                         f'{iobuf} open_drain_{index}_{bit}(.IO({pad}), .I(1\'b0), '
                         f'.T(!{low}), .O({sample}));']
            physical = f'pad_input_{index}'
        if pin.input:
            io = layout.io[pin.input]
            logical = ('io_' + pin.input if width == io.width else
                       _slice('io_' + pin.input, pin.source_bit, width, io.width))
            if io.clock is None or _spi_signal(layout, board, pin.input):
                body.append(f'assign {logical} = {physical};')
            else:
                vector = f'[{width - 1}:0] ' if width > 1 else ''
                sample = samples[index]
                body += ['// Shared level sample; bits changing together are not an atomic bus transfer.',
                         f'(* ASYNC_REG = "TRUE" *) logic {vector}sample_{sample}_meta, sample_{sample}_sync;',
                         f'always_ff @(posedge domain_{io.clock}_clk or negedge domain_{io.clock}_n_rst)',
                         f"    if (!domain_{io.clock}_n_rst) begin sample_{sample}_meta <= '0; sample_{sample}_sync <= '0; end",
                         f'    else begin sample_{sample}_meta <= {physical}; sample_{sample}_sync <= sample_{sample}_meta; end',
                         f'assign {logical} = sample_{sample}_sync;']
        if pin.output:
            for bit in range(width):
                pad = _slice(resource['port'], pin.bit + bit, 1, resource['width'])
                value = _slice('io_' + pin.output, pin.source_bit + bit, 1, layout.io[pin.output].width)
                if pin.output in spi_clocks:
                    # Keep the forwarded clock on the output buffer's data path. A reset-driven
                    # tristate T introduces another clock propagation path; SPI
                    # itself parks SCK low during reset.
                    obuf = buffers.get('output')
                    if not rtl_identifier(obuf):
                        raise ValueError('Forwarded SPI clocks require a platform output pin buffer')
                    body.append(f'{obuf} spi_clock_{spi_clocks[pin.output]}(.I({value}), .O({pad}));')
                elif 'enable' in resource['directions']:
                    enable = _slice('io_' + pin.enable, pin.source_bit + bit, 1, layout.io[pin.enable].width) if pin.enable else "1'b1"
                    body.append(f"assign {pad} = {enable} ? {value} : 1'bz;")
                else:
                    body.append(f'assign {pad} = {value};')
    # Unclaimed bits of selected output resources receive safe idle drives.
    for resource in selected_resources.values():
        if 'output' not in resource['directions']:
            continue
        for bit in range(resource['width']):
            if (resource['port'], bit) not in driven:
                value = "1'bz" if 'enable' in resource['directions'] else "1'b0"
                body.append(f"assign {_slice(resource['port'], bit, 1, resource['width'])} = {value};")
    for name in layout.instances:
        system_ports += [f".{name}_dbg_addr('0)", f".{name}_dbg_write(1'b0)",
                         f".{name}_dbg_data_in('0)", f'.{name}_dbg_data()', f'.{name}_halted()']
    body.append('prism_system system_i(\n    ' + ',\n    '.join(system_ports) + '\n);')
    rtl = ('// Generated static platform integration; edit the system/board declarations.\n'
           'module prism_system_fpga(\n    ' + ',\n    '.join(declarations) + '\n);\n' + '\n'.join(body) + '\nendmodule\n')

    if layout.upstream_units:
        layout.check_units('\n'.join([rtl, *(path.read_text('latin-1') for path in adapter_sources)]))

    # XDC's restricted interpreter does not execute nested Tcl source commands.
    # Flatten only these derived artifacts; platform fragments remain canonical.
    constraint_lines = ['# Generated from platform-owned constraint fragments.']
    for path in constraints:
        constraint_lines += ['# Derived from ' + str(path), path.read_text()]
    for key, value in platform.get('configuration_properties', {}).items():
        if not IDENTIFIER.fullmatch(key) or not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9_.+-]+', value):
            raise ValueError(f'Invalid platform configuration property {key!r}')
        constraint_lines.append(f'set_property {key} {value} [current_design]')
    constraint_lines += ['# Asynchronous inputs use false paths; SPI returns are timed below.',
                         f'set_false_path -from [get_ports {reset_port}]']
    if controller:
        # storage_ready launches in the controller's user clock and reaches
        # every domain's release chain, which synchronizes reset_ready itself.
        constraint_lines.append('set_false_path -to [get_pins -filter {REF_PIN_NAME == CLR} '
                                '-of_objects [get_cells {domain_*_release_reg[*]}]]')
    timed_pads = {(resource['port'], pin.bit + bit)
                  for _, _, returns in spi_bindings for pin, resource, width in returns for bit in range(width)}
    for resource in selected_resources.values():
        selector = resource['port'] + ('[*]' if resource['width'] > 1 else '')
        if 'input' in resource['directions']:
            for bit in range(resource['width']):
                if (resource['port'], bit) not in timed_pads:
                    pad = _slice(resource['port'], bit, 1, resource['width'])
                    constraint_lines.append('set_false_path -from [get_ports ' + _tcl(pad) + ']')
        if 'output' in resource['directions']:
            constraint_lines.append('set_false_path -to [get_ports ' + _tcl(selector) + ']')
    for index, (timing, (clock_pin, clock_resource, _), returns) in enumerate(spi_bindings):
        domain = layout.instances[timing.soc].peripheral_clock
        endpoint = clock_endpoint(clock, domain, bindings[domain])
        clock_pad = _slice(clock_resource['port'], clock_pin.bit, 1, clock_resource['width'])
        name = f'board_spi_{index}'
        pads = [_slice(resource['port'], pin.bit + bit, 1, resource['width'])
                for pin, resource, width in returns for bit in range(width)]
        selector = '[get_ports {' + ' '.join(pads) + '}]'
        # SPI samples on the peripheral edge that raises SCK, before its pad
        # transition. The falling SCK pad edge launches the peer's next bit.
        # This generated clock includes FPGA SCK insertion delay; the external
        # budget adds peer clock-to-data and both board traces (UG903).
        # Capture enables are separated by at least min_divider input clocks.
        # Move setup by that count, then restore the conservative same-launch
        # hold edge. A faster firmware DIVIDER invalidates this timing contract.
        constraint_lines += [f'# {timing.soc}.{timing.peripheral}: firmware DIVIDER >= {timing.min_divider}; '
                             f'device plus traces <= {timing.input_delay_ns:g} ns.',
                             f'create_generated_clock -name {name} -source [{endpoint}] '
                             f'-divide_by {2 * timing.min_divider} [get_ports {_tcl(clock_pad)}]',
                             f'set_input_delay -clock {name} -clock_fall -max {timing.input_delay_ns:g} {selector}',
                             f'set_input_delay -clock {name} -clock_fall -min 0 {selector}']
        if timing.min_divider > 1:
            constraint_lines += [f'set_multicycle_path {timing.min_divider} -setup -end -from {selector}',
                                 f'set_multicycle_path {timing.min_divider - 1} -hold -end -from {selector}']
    constraint_lines.extend(clock_uncertainty(clock, bindings, len(spi_bindings)))
    # Constrain reviewed CDC endpoints individually; retain inter-domain timing
    # for the MMIO bundles and timing between IRQ synchronizer stages.
    synth_lines = ['# Hardware operation; no application images are selected.',
                   'set output [file dirname [file normalize [info script]]]',
                   'create_project -in_memory -part ' + _tcl(part)]
    ip_inputs = controller_ip_inputs(Path(board.memory.controller)) if board.memory else []
    if ip_inputs:
        synth_lines.append('source ' + _tcl(ip_inputs[0]))
    if layout.include_dirs:
        synth_lines.append('set_property include_dirs [list ' + ' '.join(map(_tcl, layout.include_dirs)) +
                           '] [current_fileset]')
    if controller:
        for filename in controller[1]['memory_controller'].get('init_files', []):
            image = Path(board.memory.controller).parent / filename
            if not image.is_file():
                raise ValueError(f'Missing controller initialization file: {image}')
            adapter_manifests.append(image)
            synth_lines.append(f'file copy -force {_tcl(image)} $output')
        synth_lines.append('cd $output')
    synth_lines += [('read_verilog ' if path.suffix == '.v' else 'read_verilog -sv ') + _tcl(path) for path in [*layout.sources, *adapter_sources, source]]
    synth_lines += ['synth_design -top prism_system_fpga -part ' + _tcl(part) + ' -flatten_hierarchy rebuilt' +
                    ''.join(' ' + word for word in synth_options(goal)),
                    'read_xdc ' + _tcl(xdc),
                    'source ' + _tcl(ROOT / 'scripts/vivado/mmio_cdc.tcl'),
                    'constrain_mmio_cdc',
                    'source ' + _tcl(ROOT / 'scripts/vivado/interrupt_cdc.tcl'),
                    'constrain_interrupt_cdc',
                    'source ' + _tcl(ROOT / 'scripts/vivado/soc_reset.tcl'),
                    'constrain_soc_reset',
                    'source ' + _tcl(ROOT / 'scripts/vivado/physical_io.tcl'),
                    f'assert_board_constraints {input_port}',
                    'source ' + _tcl(ROOT / 'scripts/vivado/system_clocks.tcl')]
    domain_records = []
    requirements = list(peripheral_clock_requirements(layout))
    if board.adc:
        requirements.append((layout.instances[board.adc.soc].peripheral_clock,
                             board.adc.resource, adapter.get('peripheral_clock')))
    for name, divider in bindings.items():
        endpoint = clock_endpoint(clock, name, divider, quiet=True)
        owners = ' '.join(soc.name for soc in layout.instances.values() if soc.clock == name)
        fixed = int(isinstance(divider, ControllerClock) or any(
            domain == name and requirement and requirement['min_hz'] == requirement['max_hz']
            for domain, _, requirement in requirements))
        used = int(any(soc.peripheral_clock == name for soc in layout.instances.values()))
        requested = next(source.mhz for source in board.clocks if source.domain == name)
        domain_records.append(f'[list {_tcl(name)} [get_clocks -quiet -of_objects [{endpoint}]] '
                              f'{requested:.15g} {_tcl(owners)} {fixed} {used}]')
    # See report_system_clocks for the domain record and divider grid.
    clock_lines = ['set system_clock_domains [list ' + ' '.join(domain_records) + ']',
                   f"set system_clock_grid [list {clock['vco_hz'] / 1_000_000:g} "
                   f"{clock['min_divider']} {clock['max_divider']}]"]
    synth_lines += [*clock_lines,
                    'set clock_summary [report_system_clocks $output post_synth $system_clock_domains {*}$system_clock_grid]',
                    'write_checkpoint -force [file join $output post_synth.dcp]',
                    'report_timing_summary -file [file join $output timing_summary.rpt]',
                    'report_utilization -hierarchical -file [file join $output utilization.rpt]']
    if getattr(layout, 'uart_bridges', {}):
        # A retained bridge flag crosses into each independent CPU domain.
        # Exempt only the first level-sampler D and local async-reset pins.
        position = synth_lines.index('constrain_mmio_cdc') + 1
        synth_lines[position:position] = ['source ' + _tcl(ROOT / 'scripts/vivado/system_uart.tcl'),
                                         'constrain_system_uart']
    # The implementation script reopens the checkpoint, whose saved constraints
    # include every CDC and board constraint applied above. timing.json is
    # written before the timing assertion so a failed attempt still reports
    # its slack.
    implement_lines = ['# Hardware operation; places and routes post_synth.dcp with one strategy.',
                       'lassign $argv threads output strategy_file',
                       'set_param general.maxThreads $threads',
                       'set output [file normalize $output]',
                       'file mkdir $output',
                       'file delete -force [file join $output prism_system.bit]',
                       'open_checkpoint ' + _tcl(output / 'post_synth.dcp'),
                       'source ' + _tcl(ROOT / 'scripts/vivado/system_clocks.tcl'),
                       'source ' + _tcl(ROOT / 'scripts/vivado/strategy_steps.tcl'),
                       'source [file normalize $strategy_file]',
                       *clock_lines,
                       'run_strategy_steps $prism_place_steps',
                       'run_strategy_steps $prism_route_steps',
                       'write_checkpoint -force [file join $output post_route.dcp]',
                       'report_timing_summary -report_unconstrained -check_timing_verbose -file [file join $output timing_summary.rpt]',
                       'report_timing -delay_type max -max_paths 10 -file [file join $output setup_paths.rpt]',
                       'report_timing -delay_type min -max_paths 10 -file [file join $output hold_paths.rpt]',
                       'report_route_status -file [file join $output route_status.rpt]',
                       'report_utilization -file [file join $output utilization.rpt]',
                       'report_drc -file [file join $output drc.rpt]',
                       'write_timing_result $output $prism_strategy',
                       'set clock_summary [report_system_clocks $output post_route $system_clock_domains {*}$system_clock_grid]',
                       'assert_system_timing $output $clock_summary']
    # The caller runs this only on the routed checkpoint of an attempt that
    # passed the assertion above.
    bitstream_lines = ['# Hardware operation; writes the bitstream of a routed checkpoint.',
                       'lassign $argv threads checkpoint bitstream',
                       'set_param general.maxThreads $threads',
                       'file delete -force $bitstream',
                       'open_checkpoint $checkpoint',
                       'write_bitstream -force $bitstream']

    # Vivado can exit successfully after a top-level Tcl error. Make failure
    # explicit so orchestration cannot report a missing artifact as a pass.
    # Status 1 with timing_miss.txt is how implementation.py recognizes a
    # timing miss.
    def guarded(lines):
        script = 'if {[catch {\n' + '\n'.join(lines) + '\n} message options]} {\n'
        return script + 'puts stderr $message\nputs stderr [dict get $options -errorinfo]\nexit 1\n}\nexit 0\n'
    write_changed(source, rtl)
    write_changed(xdc, '\n'.join(constraint_lines) + '\n')
    write_changed(synthesis_tcl, guarded(synth_lines))
    synthesis_inputs = [*load_platform(manifest)[1], ROOT / 'scripts/vivado/mmio_cdc.tcl', ROOT / 'scripts/vivado/interrupt_cdc.tcl',
                        ROOT / 'scripts/vivado/soc_reset.tcl', ROOT / 'scripts/vivado/physical_io.tcl',
                        ROOT / 'scripts/vivado/system_clocks.tcl', layout.generated / 'manifest.json', *constraints,
                        *layout.sources, *adapter_sources, *adapter_manifests, *ip_inputs, source, xdc, synthesis_tcl]
    if getattr(layout, 'uart_bridges', {}):
        synthesis_inputs.append(ROOT / 'scripts/vivado/system_uart.tcl')
    inputs = list(synthesis_inputs)
    if stage != 'synth':
        write_changed(tcl, guarded(implement_lines))
        inputs += [tcl, TABLE, ROOT / 'scripts/vivado/strategy_steps.tcl']
    if stage == 'bitstream':
        write_changed(bitstream_tcl, guarded(bitstream_lines))
        inputs.append(bitstream_tcl)
    record = {'board': asdict(board), 'stage': stage,
              'inputs': {str(path): hashlib.sha256(path.read_bytes()).hexdigest() for path in inputs}}
    record_path = output / 'manifest.json'
    write_changed(record_path, json.dumps(record, indent=2) + '\n')
    return {'source': source, 'xdc': xdc, 'tcl': tcl, 'synthesis_tcl': synthesis_tcl, 'bitstream_tcl': bitstream_tcl,
            'synthesis_inputs': synthesis_inputs, 'manifest': record_path, 'top': 'prism_system_fpga'}
