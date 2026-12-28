"""Bind a system to platform clocks, pads and constraint fragments.

Called by workflow.py system operations and system_boot.
board_design turns Board/SystemLayout inputs into a top-level SV adapter and
an XDC (Vivado-family) or SDC plus QSF (Quartus) constraint set; render_board
adds the Vivado operation Tcl and provenance JSON (scripts/build/toolchains/vivado.py).
Rejects unrealizable clocks, pin conflicts, missing routes and colliding
board-top port and adapter declaration names."""
from dataclasses import dataclass
from fractions import Fraction
import json
import math
from pathlib import Path
import re

from scripts.build import manifests
from scripts.build.components import Components, IDENTIFIER, path_list, rtl_identifier
from scripts.build.manifests import write_changed
from scripts.build.platforms import load_platform, part_number, platform_path

ROOT = Path(__file__).resolve().parents[2]
# Pad level that holds the system in reset, from system_clock.reset_active; default low.
RESET_LEVELS = ('low', 'high')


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


def _is_quartus(platform):
    return platform.get('toolchain', 'vivado') == 'quartus'


def clock_resources(platform):
    """Validate the platform's static clock adapter parameters."""
    clock = platform.get('system_clock', {})
    is_quartus = _is_quartus(platform)
    if is_quartus != (clock.get('primitive') == 'altera_iopll'):
        raise ValueError('Quartus platforms require system_clock.primitive = "altera_iopll"; '
                         'other platforms cannot use it')
    if 'reset_release' in clock and not is_quartus:
        raise ValueError('system_clock.reset_release is only supported on Quartus platforms')
    names = ('input_port', 'reset_port', 'primitive') if is_quartus else ('input_port', 'reset_port', 'primitive', 'buffer')
    counts = ('input_hz', 'vco_hz', 'max_generated_domains', 'min_divider', 'max_divider', 'output_count')
    if not is_quartus:
        counts = (*counts, 'input_divider')
    uncertainty = clock.get('uncertainty_ns')
    if (any(not rtl_identifier(clock.get(key)) for key in names) or
            ('reset_release' in clock and not rtl_identifier(clock['reset_release'])) or
            any(type(clock.get(key)) is not int or clock[key] <= 0 for key in counts) or
            not clock['min_divider'] <= clock['max_divider'] or
            not clock['max_generated_domains'] <= clock['output_count'] or
            not isinstance(uncertainty, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+)?', uncertainty) or
            (not is_quartus and (
                not isinstance(clock.get('vco_range_hz'), list) or len(clock['vco_range_hz']) != 2 or
                any(type(hz) is not int or hz <= 0 for hz in clock['vco_range_hz']) or
                not clock['vco_range_hz'][0] <= clock['vco_hz'] <= clock['vco_range_hz'][1] or
                type(clock.get('inverted_output_count')) is not int or
                not 0 <= clock['inverted_output_count'] <= clock['output_count']
            ))):
        raise ValueError('Platform requires valid system_clock pads, primitives, limits and uncertainty')
    if clock.get('reset_active', 'low') not in RESET_LEVELS:
        raise ValueError('Platform system_clock.reset_active must be "low" or "high"')
    if is_quartus:
        return clock
    limits = clock.get('feedback_multiplier_range', [])
    step = clock.get('feedback_multiplier_step')
    multiplier = Fraction(clock['vco_hz'] * clock['input_divider'], clock['input_hz'])
    if (not isinstance(limits, list) or len(limits) != 2 or
            not all(manifests.positive_number(value) for value in limits) or
            not manifests.positive_number(step) or not limits[0] <= multiplier <= limits[1] or
            (multiplier / Fraction(str(step))).denominator != 1):
        raise ValueError('Platform VCO requires a realizable feedback multiplier within its declared limits')
    return clock


def reset_levels(clock):
    """(released, asserted): RTL expressions of the reset pad for its declared reset_active level."""
    port = clock['reset_port']
    if clock.get('reset_active', 'low') == 'low':
        return port, f'!{port}'
    return f'!{port}', port


def clock_hz(clock, divider):
    """Return the clock's integer frequency in Hz for firmware."""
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


def _board_scope_names(clock, layout, board, bindings, generated, selected_resources, links, spi_bindings,
                       *, is_quartus=False):
    """Ports and declarations that share the prism_system_fpga scope, as board_design emits them."""
    names = [clock['input_port'], clock['reset_port'], 'locked', 'reset_ready', 'system_i']
    if clock.get('reset_release'):
        names += ['ninit_done', 'reset_release_i']
    names += [resource['port'] for resource in selected_resources.values()]
    if generated:
        if is_quartus:
            names += ['clock_raw', 'clock_manager']
        else:
            names += ['feedback_raw', 'feedback', 'clock_raw', 'feedback_buffer', 'clock_manager']
    for name, divider in bindings.items():
        names += [f'domain_{name}_clk', f'domain_{name}_n_rst', f'domain_{name}_release']
        if name in generated and not is_quartus:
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


def _controller_clock(path, settings, clock, board, domain):
    """Check the controller input and output before using its clock for RTL or firmware."""
    if any(type(settings.get(key)) is not int or settings[key] <= 0
           for key in ('input_hz', 'user_hz', 'capacity_bytes')):
        raise ValueError(f'{path}: controller requires positive clock rates and capacity')
    rates = {source.domain: source.mhz * 1000000 for source in board.clocks
             if type(source.mhz) in (int, float)}
    # Board rates are in MHz. Allow representation error in the conversion to Hz.
    if (clock['input_hz'] != settings['input_hz'] or domain not in rates or
            not math.isclose(rates[domain], settings['user_hz'], rel_tol=1e-12, abs_tol=0)):
        raise ValueError(f'{path}: controller reference or user clock mismatch')
    return settings['user_hz']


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
    domain = layout.instances[binding.soc].clock
    _controller_clock(path, settings, clock, board, domain)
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


def bind_clocks(sources, domains, clock, controlled, requirements=()):
    """Return {domain: VCO divider, None for the oscillator, or ControllerClock} for the requested rates.

    controlled maps a domain that a memory controller generates to its rate in Hz.
    """
    bindings = {}
    for source in sources:
        if source.domain not in domains or source.domain in bindings:
            raise ValueError(f'{source.domain}: unknown or duplicate clock-domain binding')
        if type(source.mhz) not in (int, float) or (type(source.mhz) is float and not math.isfinite(source.mhz)) or source.mhz <= 0:
            raise ValueError(f'{source.domain}: requested MHz must be a finite positive number')
        if source.domain in controlled:
            bindings[source.domain] = ControllerClock(controlled[source.domain])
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
    if set(bindings) != set(domains):
        raise ValueError('Every system clock domain requires exactly one board binding')
    if sum(isinstance(divider, int) for divider in bindings.values()) > clock['max_generated_domains']:
        raise ValueError(f"Platform supports at most {clock['max_generated_domains']} generated clock domains; "
                         'SoC count is independent')
    for domain, owner, requirement in requirements:
        _check_peripheral_clock(owner, requirement, clock, bindings[domain])
    return bindings


def domain_rates(system, board, requirements=()):
    """Return {domain: integer Hz} that the board realizes for a load_system() result."""
    data, _ = load_platform(platform_path(board.platform))
    clock = clock_resources(data)
    controlled = {}
    if board.memory:
        path = Path(board.memory.controller)
        controller = Components().load(path)
        domain = next(soc.clock for soc in system.socs if soc.name == board.memory.soc)
        controlled[domain] = _controller_clock(path, controller.get('memory_controller', {}), clock, board, domain)
    bindings = bind_clocks(board.clocks, {domain.name for domain in system.clocks}, clock, controlled, requirements)
    return {domain: clock_hz(clock, divider) for domain, divider in bindings.items()}


def bind_board(layout, board):
    """Validate a board declaration against the platform manifest and system IO.

    system_boot.prepare calls this before compiling boot services, and
    board_design before emitting the adapter. Returns (manifest path, part,
    {domain: VCO divider}, domains that need an MMCM output, selected resources,
    [(pin, resource, width)], constraint fragment paths, driven (port, bit) set).
    """
    manifest = platform_path(board.platform)
    data, platform_files = load_platform(manifest)
    clock = clock_resources(data)
    part = part_number(data)
    controller = memory_controller(layout, board, data, clock)
    controlled = {}
    if controller:
        controlled = {layout.instances[board.memory.soc].clock: controller[1]['memory_controller']['user_hz']}
    bindings = bind_clocks(board.clocks, layout.clocks, clock, controlled, peripheral_clock_requirements(layout))
    generated = [name for name, divider in bindings.items() if isinstance(divider, int)]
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
    names = _board_scope_names(clock, layout, board, bindings, generated, selected_resources, links, spi_bindings,
                               is_quartus=_is_quartus(data))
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


def device_clock_requirements(instance, devices, domains):
    """Pair each installed device's clock limits with its assigned domain."""
    for device, domain in zip(devices, domains, strict=True):
        yield domain, f"{instance}.{device['name']}", device['data'].get('peripheral_clock')


def peripheral_clock_requirements(layout):
    """Yield component clock requirements paired with the domains driving them."""
    for soc in layout.instances.values():
        yield from device_clock_requirements(soc.name, layout.layouts[soc.name].peripherals, layout.device_domains[soc.name])
    for name, record in getattr(layout, 'uart_bridges', {}).items():
        yield record['clock'], name, record['clock_requirement']


def clock_endpoint(clock, domain, divider, *, quiet=False, generated=(), is_quartus=False):
    """Return the SDC/XDC selector for the domain's reference port or clock output."""
    if isinstance(divider, ControllerClock):
        return 'get_nets ' + ('-quiet ' if quiet else '') + _tcl(f'domain_{domain}_clk')
    if divider is None:
        return 'get_ports ' + clock['input_port']
    if is_quartus:
        index = generated.index(domain)
        return f'get_clock_info -targets [get_clocks {{*clock_manager*outclk{index}}}]'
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


@dataclass(frozen=True)
class BoardDesign:
    """A validated board binding and the toolchain-independent files that board_design writes.

    directory holds source (the board-top adapter, top) and xdc (board.xdc, or
    board.sdc with qsf board.qsf for Quartus platforms; also as xdc_lines).
    sources lists every RTL file of the board top in read order, ending with
    source. inputs lists the files that determine source, xdc and qsf.
    requirements pairs each clock domain with a
    component's peripheral_clock requirement, including the ADC adapter's.
    memory_controller is true when board.memory binds an external RAM
    controller; ip_inputs lists its IP generation script followed by the files
    that script reads, and init_files the initialization images its RTL reads
    by name from the synthesis directory. Toolchain writers in scripts/build/toolchains/ add their scripts and
    results beside these files or in a subdirectory of directory.
    """
    layout: object
    board: Board
    manifest: Path
    platform: dict
    part: str
    clock: dict
    bindings: dict
    generated: list
    selected_resources: dict
    links: list
    constraints: list
    spi_bindings: list
    directory: Path
    source: Path
    xdc: Path  # board.xdc on Vivado-family platforms; board.sdc on Quartus platforms
    xdc_lines: list
    sources: list
    adapter_manifests: list
    requirements: list
    inputs: list
    top: str = 'prism_system_fpga'
    memory_controller: bool = False
    ip_inputs: list = ()
    init_files: list = ()
    qsf: Path | None = None


def top_ports(design):
    """{port: width} of the board top: the reference clock and reset pads and each selected resource."""
    ports = {design.clock['input_port']: 1, design.clock['reset_port']: 1}
    ports.update({resource['port']: resource['width'] for resource in design.selected_resources.values()})
    return ports


def _xdc_words(line):
    """Split one XDC command into words, keeping [...] and {...} groups whole."""
    words, depth, current = [], 0, ''
    for character in line:
        if character in '[{':
            depth += 1
        elif character in ']}' and depth:
            depth -= 1
        if character.isspace() and depth == 0:
            if current:
                words.append(current)
            current = ''
        else:
            current += character
    if current:
        words.append(current)
    return words


def xdc_commands(lines):
    """Yield (line number, words) for each command in XDC LINES; comments and blank lines are skipped.

    A line ending in a backslash continues on the next line.
    """
    pending, first = '', None
    for number, line in enumerate(lines, 1):
        stripped = line.strip()
        if not pending and (not stripped or stripped.startswith('#')):
            continue
        first = first or number
        if stripped.endswith('\\'):
            pending += stripped[:-1] + ' '
            continue
        words = _xdc_words(pending + stripped)
        pending = ''
        yield first, words
        first = None


def _port_pads(selector, ports):
    """Pads that a [get_ports ...] selector names, expanding name[*] and whole vectors."""
    match = re.fullmatch(r'\[get_ports\s+(.*)\]', selector)
    if not match:
        return set()
    pads = set()
    for name in match.group(1).strip('{} ').split():
        bit = re.fullmatch(r'([A-Za-z_][A-Za-z0-9_]*)\[(\d+|\*)\]', name)
        port, index = (bit.group(1), bit.group(2)) if bit else (name, None)
        width = ports.get(port)
        if width is None:
            continue
        if width == 1:
            pads.add(port)
        elif index is None or index == '*':
            pads.update(f'{port}[{n}]' for n in range(width))
        elif int(index) < width:
            pads.add(f'{port}[{index}]')
    return pads


def constrained_ports(xdc_lines, ports):
    """Return {pad: {property: value}} that the set_property commands of XDC_LINES assign to PORTS.

    PORTS maps a port name to its width; a pad is the port name for width 1
    and name[bit] otherwise. Both set_property NAME VALUE [get_ports ...] and
    set_property -dict {NAME VALUE ...} [get_ports ...] count; a pad no command
    names is absent from the result.
    """
    result = {}
    for _, words in xdc_commands(xdc_lines):
        if words[0] != 'set_property' or len(words) < 3:
            continue
        if words[1] == '-dict' and len(words) == 4:
            pairs = words[2].strip('{}').split()
            properties = dict(zip(pairs[::2], pairs[1::2]))
        elif len(words) == 4:
            properties = {words[1]: words[2]}
        else:
            continue
        for pad in _port_pads(words[-1], ports):
            result.setdefault(pad, {}).update(properties)
    return result


def board_design(layout, board):
    """Validate the board binding and write the board-top adapter and literal XDC for a synthesis layout.

    Files go to <layout.generated>/board/; see BoardDesign for the result.
    """
    if layout.generated.name != 'synth':
        raise ValueError('Board generation requires SystemLayout(synthesis=True), without application images')
    if layout.architecture is None:
        raise ValueError('Board generation requires a SystemLayout built with its board, whose platform selects '
                         'the memory primitives')
    provenance = json.loads((layout.generated / 'manifest.json').read_text())
    if any(soc.get('images') for soc in provenance['socs']):
        raise ValueError('Board synthesis does not accept application images')
    manifest, part, bindings, generated, selected_resources, links, constraints, driven = bind_board(layout, board)
    platform, platform_files = load_platform(manifest)
    clock = clock_resources(platform)
    input_port, reset_port = clock['input_port'], clock['reset_port']
    spi_bindings = _spi_bindings(layout, board, links)
    spi_clocks = {record[1][0].output: index for index, record in enumerate(spi_bindings)}
    output = layout.generated / 'board'
    is_quartus = _is_quartus(platform)
    source = output / 'prism_system_fpga.sv'
    xdc = output / ('board.sdc' if is_quartus else 'board.xdc')
    qsf = output / 'board.qsf' if is_quartus else None
    # Physical top ports come from selected resources; bidirectional banks become inouts.
    declarations = [f'input wire {input_port}, {reset_port}']
    for resource in selected_resources.values():
        directions = set(resource['directions'])
        direction = 'inout' if {'input', 'output'} <= directions else ('input' if 'input' in directions else 'output')
        width = f"[{resource['width'] - 1}:0] " if resource['width'] > 1 else ''
        declarations.append(f"{direction} wire {width}{resource['port']}")
    released, asserted = reset_levels(clock)
    reset_release = clock.get('reset_release')
    init_gate = '!ninit_done && ' if reset_release else ''
    pll_reset = f'ninit_done || ({asserted})' if reset_release else asserted
    body = ['// Static clock domains; reset assertion is coordinated across CPU and peripherals.',
            'wire locked;']
    if reset_release:
        body += ['wire ninit_done;', 'prism_reset_release reset_release_i(.ninit_done(ninit_done));']
    controller = memory_controller(layout, board, platform, clock)
    memory_domain = layout.instances[board.memory.soc].clock if controller else None
    if controller:
        body += ['wire storage_ready;',
                 f'wire reset_ready = {init_gate}{released} && locked && storage_ready;']
    else:
        body.append(f'wire reset_ready = {init_gate}{released} && locked;')
    if generated:
        if is_quartus:
            body.append(f'wire [{len(generated) - 1}:0] clock_raw;')
            ports = [f'.refclk({input_port})', f'.rst({pll_reset})', '.locked(locked)',
                     *(f'.outclk_{index}(clock_raw[{index}])' for index in range(len(generated)))]
            body.append('prism_iopll clock_manager(\n    ' + ',\n    '.join(ports) + '\n);')
        else:
            # The static adapter uses the MMCM port contract. CLKOUT0 takes a real
            # divider literal and the other outputs take integer literals.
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
                     '.LOCKED(locked)', ".PWRDWN(1'b0)", f'.RST({pll_reset})']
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
            if is_quartus:
                body.append(f'assign {signal}_clk = clock_raw[{generated.index(name)}];')
            else:
                body.append(f"{clock['buffer']} clock_buffer_{name}(.I(clock_raw[{generated.index(name)}]), .O({signal}_clk));")
        system_ports += [f'.{name}_clk({signal}_clk)', f'.{name}_n_rst({signal}_n_rst)']
    # Cold validity reset is configuration/power-on state in the bridge domain
    # and stays released during application reset.
    for name, record in getattr(layout, 'uart_bridges', {}).items():
        if reset_release:
            body += [f'logic [2:0] {name}_cold_release = 0;',
                     f'always_ff @(posedge domain_{record["clock"]}_clk or posedge ninit_done)',
                     f'    if (ninit_done) {name}_cold_release <= 0;',
                     f"    else {name}_cold_release <= {{{name}_cold_release[1:0], 1'b1}};"]
        else:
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
        adapter_sources = layout.component_sources(components, adapter_path, 'adapter')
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
        adapter_sources.extend(layout.component_sources(components, path, 'adapter'))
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
            if not is_quartus and not rtl_identifier(iobuf):
                raise ValueError('Open-drain pins require a platform bidirectional pin buffer')
            vector = f'[{width - 1}:0] ' if width > 1 else ''
            body.append(f'wire {vector}pad_input_{index};')
            for bit in range(width):
                pad = _slice(resource['port'], pin.bit + bit, 1, resource['width'])
                low = _slice('io_' + pin.drive_low, pin.source_bit + bit, 1, layout.io[pin.drive_low].width)
                sample = _slice(f'pad_input_{index}', bit, 1, width)
                if rtl_identifier(iobuf):
                    body += ['// The controller state releases T during reset and when idle.',
                             f'{iobuf} open_drain_{index}_{bit}(.IO({pad}), .I(1\'b0), '
                             f'.T(!{low}), .O({sample}));']
                else:
                    body += [f"assign {pad} = {low} ? 1'b0 : 1'bz;",
                             f'assign {sample} = {pad};']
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
                    if rtl_identifier(obuf):
                        body.append(f'{obuf} spi_clock_{spi_clocks[pin.output]}(.I({value}), .O({pad}));')
                    elif is_quartus:
                        body.append(f'assign {pad} = {value};')
                    else:
                        raise ValueError('Forwarded SPI clocks require a platform output pin buffer')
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
    # Quartus separates physical pin/device settings (board.qsf) from timing (board.sdc).
    qsf_lines = ['# Generated from platform-owned constraint fragments.'] if is_quartus else None
    constraint_lines = ['# Generated board timing constraints.'] if is_quartus else [
        '# Generated from platform-owned constraint fragments.'
    ]
    physical_lines = qsf_lines if is_quartus else constraint_lines
    if not is_quartus:
        constraint_lines.append(f'create_clock -name board_clk -period {1e9 / clock["input_hz"]:.3f} '
                                f'[get_ports {clock["input_port"]}]')
    for path in constraints:
        text = path.read_text()
        if not is_quartus and any(words[0] == 'create_clock' and _port_pads(words[-1], {clock['input_port']: 1})
                                  for _, words in xdc_commands(text.splitlines())):
            raise ValueError(f'{path}: remove create_clock on {clock["input_port"]}; '
                             'the platform\'s system_clock.input_hz sets its period')
        physical_lines += ['# Derived from ' + str(path), text]
    value_pattern = r'[A-Za-z0-9_.+ -]+' if is_quartus else r'[A-Za-z0-9_.+-]+'
    for key, value in platform.get('configuration_properties', {}).items():
        if (not IDENTIFIER.fullmatch(key) or not isinstance(value, str) or
                value != value.strip() or not re.fullmatch(value_pattern, value)):
            raise ValueError(f'Invalid platform configuration property {key!r}')
        physical_lines.append(f'set_global_assignment -name {key} "{value}"' if is_quartus
                              else f'set_property {key} {value} [current_design]')
    constraint_lines += ['# Asynchronous inputs use false paths; SPI returns are timed below.',
                         f'set_false_path -from [get_ports {reset_port}]']
    if not is_quartus and controller:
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
        endpoint = clock_endpoint(clock, domain, bindings[domain], generated=generated, is_quartus=is_quartus)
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
        constraint_lines.append(f'# {timing.soc}.{timing.peripheral}: firmware DIVIDER >= {timing.min_divider}; '
                                f'device plus traces <= {timing.input_delay_ns:g} ns.')
        if is_quartus:
            # Chain through the SCK register so Quartus includes clock-insertion skew.
            constraint_lines += [
                f'set prism_spi_sck_{index} [get_fanins -synch [get_ports {_tcl(clock_pad)}]]',
                f'if {{[get_collection_size $prism_spi_sck_{index}] == 0}} {{',
                f'    post_message -type critical_warning "PRISM_SPI: no synchronous driver for {_tcl(clock_pad)}"',
                '}',
                f'create_generated_clock -name {name}_reg -source [{endpoint}] '
                f'-divide_by {2 * timing.min_divider} $prism_spi_sck_{index}',
                f'create_generated_clock -name {name} -source $prism_spi_sck_{index} [get_ports {_tcl(clock_pad)}]',
            ]
        else:
            constraint_lines.append(f'create_generated_clock -name {name} -source [{endpoint}] '
                                    f'-divide_by {2 * timing.min_divider} [get_ports {_tcl(clock_pad)}]')
        constraint_lines += [f'set_input_delay -clock {name} -clock_fall -max {timing.input_delay_ns:g} {selector}',
                             f'set_input_delay -clock {name} -clock_fall -min 0 {selector}']
        if timing.min_divider > 1:
            constraint_lines += [f'set_multicycle_path {timing.min_divider} -setup -end -from {selector}',
                                 f'set_multicycle_path {timing.min_divider - 1} -hold -end -from {selector}']
    if not is_quartus:
        constraint_lines.extend(clock_uncertainty(clock, bindings, len(spi_bindings)))
    # A controller may generate its IP before synthesis and read
    # initialization images by name from the synthesis directory.
    ip_inputs = controller_ip_inputs(Path(board.memory.controller)) if board.memory else []
    init_files = []
    if controller:
        for filename in controller[1]['memory_controller'].get('init_files', []):
            image = Path(board.memory.controller).parent / filename
            if not image.is_file():
                raise ValueError(f'Missing controller initialization file: {image}')
            adapter_manifests.append(image)
            init_files.append(image)
    requirements = list(peripheral_clock_requirements(layout))
    if board.adc:
        requirements.append((layout.instances[board.adc.soc].peripheral_clock,
                             board.adc.resource, adapter.get('peripheral_clock')))
    xdc_text = '\n'.join(constraint_lines) + '\n'
    write_changed(source, rtl)
    write_changed(xdc, xdc_text)
    if qsf is not None:
        write_changed(qsf, '\n'.join(qsf_lines) + '\n')
    inputs = [*platform_files, layout.generated / 'manifest.json', *constraints, *layout.sources,
              *adapter_sources, *adapter_manifests, *ip_inputs, source, xdc, *([qsf] if qsf is not None else [])]
    return BoardDesign(layout=layout, board=board, manifest=manifest, platform=platform, part=part, clock=clock,
                       bindings=bindings, generated=generated, selected_resources=selected_resources, links=links,
                       constraints=constraints, spi_bindings=spi_bindings, directory=output, source=source, xdc=xdc,
                       xdc_lines=xdc_text.splitlines(),
                       sources=list(dict.fromkeys([*layout.sources, *adapter_sources, source])),
                       adapter_manifests=adapter_manifests, requirements=requirements, inputs=inputs,
                       memory_controller=bool(controller), ip_inputs=ip_inputs, init_files=init_files, qsf=qsf)


def render_board(layout, board, *, stage='synth', goal='fmax'):
    """Write the board design and its Vivado scripts and provenance; return their paths and the top name.

    Files go to <layout.generated>/board/. synthesize.tcl writes post_synth.dcp
    beside itself, with goal's synth_design options from
    scripts/vivado/strategies.toml. For the implement and bitstream stages,
    'tcl' is a script that places and routes that checkpoint with one strategy
    and asserts timing, writing timing_miss.txt only for a confirmed miss. It
    takes the arguments threads, attempt directory and strategy file. For the
    bitstream stage, 'bitstream_tcl' takes the arguments threads, routed
    checkpoint and bitstream path and writes that bitstream.
    'synthesis_inputs' lists the files that determine the synthesized
    checkpoint.
    """
    if stage not in ('synth', 'implement', 'bitstream'):
        raise ValueError('Board operation must be synth, implement or bitstream')
    from scripts.build.toolchains.vivado import write_board
    return write_board(board_design(layout, board), stage=stage, goal=goal)
