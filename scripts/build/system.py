"""Load system manifests and generate SoCs with independently namespaced Prism sources.

load_system() reads a system TOML (with extends) into the System and Board
records; SystemLayout validates clocks, routes, drivers and boot services and
emits isolated SoC RTL, the prism_system top and provenance JSON, and lists the
upstream sources for direct compilation. Rejects map, route, driver, clock,
image and upstream-source conflicts."""
from dataclasses import dataclass, replace
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from scripts.build import memory_primitives
from scripts.build.components import rtl_identifier
from scripts.build.layout import Layout
from scripts.build.isolation import check_units, namespace, rename_units, upstream_units
from scripts.build.manifests import write_changed
from scripts.build.system_uart import UARTBridge


DEBUG_PORTS = ('dbg_addr', 'dbg_write', 'dbg_data_in', 'dbg_data', 'halted')


def ram_debug_width(layout):
    """Number of address bits for the installed RAM's 32-bit words."""
    return (layout.memory['ram_bytes'] // 4 - 1).bit_length()


@dataclass(frozen=True)
class Clock:
    """Named logical clock domain; Board bindings supply its realized frequency."""
    name: str


@dataclass(frozen=True)
class SoC:
    """Private SoC instance with explicit CPU/peripheral domains.

    config is the SoC manifest; its boot_service key selects the boot service.
    tile_clocks names one domain per tile slot; empty puts every tile on clock.
    device_clocks pairs a peripheral name with its domain; every other
    peripheral runs on peripheral_clock.
    """
    name: str
    config: str
    clock: str
    peripheral_clock: str
    tile_clocks: tuple[str, ...] = ()
    device_clocks: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True)
class IO:
    """Logical boundary signal with direction, width and sampling/driving domain.

    width None takes the width of the SoC ports routed to this IO.
    """
    name: str
    direction: str
    width: int | None = 1
    # Domain in which a resource is sampled/driven. None means asynchronous
    # external input; the peripheral must implement its own synchronization.
    clock: str | None = None


@dataclass(frozen=True)
class Route:
    """Connect one installed peripheral port to a named system IO resource."""
    resource: str
    soc: str
    port: str


@dataclass(frozen=True)
class System:
    """Composition declaration validated and rendered by SystemLayout."""
    socs: tuple[SoC, ...]
    clocks: tuple[Clock, ...]
    io: tuple[IO, ...] = ()
    routes: tuple[Route, ...] = ()
    comparative: bool = True
    uart_bridges: tuple[UARTBridge, ...] = ()
    # (merged, kept) domain pairs that merge_clocks collapsed.
    merged_clocks: tuple[tuple[str, str], ...] = ()


def _port_lines(*lines):
    """Join SystemVerilog port or connection lines with commas, omitting empty lines."""
    return ',\n'.join(line for line in lines if line)


def _unique(items, label):
    result = {}
    for item in items:
        if not rtl_identifier(item.name) or item.name in result:
            raise ValueError(f'{label}: names must be unique RTL identifiers: {item.name}')
        result[item.name] = item
    return result


def tile_clock_domains(name, soc, layout):
    """Return the clock domain of each hart of SoC instance name, in slot order.

    Without tile_clocks every tile uses the SoC clock. A tile on another
    domain crosses to the fabric through the assembly's tile clock crossing,
    so the assembly must list the fabric's cache and coherent interfaces in
    tile_clock_crossing.interfaces and the fabric must declare
    capabilities.paced_line_beats.
    """
    harts = layout.config.get('num_tiles', 1)
    if not soc.tile_clocks:
        return (soc.clock,) * harts
    if len(soc.tile_clocks) != harts:
        raise ValueError(f'{name}: tile_clocks lists {len(soc.tile_clocks)} clock domain(s), '
                         f'but {soc.config} resolves to {harts} tile(s); list one domain per tile')
    if all(domain == soc.clock for domain in soc.tile_clocks):
        return tuple(soc.tile_clocks)
    gaps = layout.tile_clock_gaps()
    if gaps:
        raise ValueError(f'{name}: a tile clock other than {soc.clock!r} requires ' + '; '.join(gaps))
    return tuple(soc.tile_clocks)


def device_clock_domains(name, soc, layout):
    """Return the clock domain of each peripheral of SoC instance name, in bank order.

    A device on a domain other than the peripheral clock may use only the
    connections that the generated peripheral bank crosses.
    """
    from scripts.build.soc import device_clock_gap
    selected = dict(soc.device_clocks)
    devices = {device['name']: device for device in layout.peripherals}
    for device, domain in selected.items():
        if device not in devices:
            raise ValueError(f'{name}: device_clocks names {device!r}, which {soc.config} does not install')
        gap = device_clock_gap(devices[device])
        if domain != soc.peripheral_clock and gap:
            raise ValueError(f'{name}.{device}: must run on the peripheral clock because {gap}')
    return tuple(selected.get(device, soc.peripheral_clock) for device in devices)


def software_map(layout):
    # Compare address ranges and device ABIs across independently implemented SoCs.
    """Normalize address/device ABI identity for comparative systems."""
    memory = {key: value for key, value in layout.memory.items() if key not in ('backend', 'bus')}
    # Equal register bindings may use different manifest paths.
    memory['mmio'] = {**memory['mmio'], 'regions': {
        name: {key: value for key, value in region.items() if key != 'registers'}
        for name, region in memory['mmio']['regions'].items()}}
    devices = sorted((d['base'], d['bytes'], d['data'].get('interfaces', {}).get('software', d['data']['name']), d.get('interrupt'))
                     for d in layout.peripherals)
    return {'memory': memory, 'devices': devices}


class SystemLayout:
    """Validated clocks, routes, private SoC layouts and generated system artifacts.

    sources lists the compilation units in order, with upstream files first so
    that no Prism macro reaches them. include_dirs holds the headers that
    those files include.
    """

    def __init__(self, specification, *, output=None, synthesis=False, ram_images=None, rom_images=None, board=None):
        self.spec = specification
        # An FPGA build takes its memory primitives from the board's architecture.
        self.architecture = (memory_primitives.for_platform(board.platform)
                             if synthesis and board is not None else None)
        self.synthesis = synthesis
        self.output = Path(output or ROOT / 'build/system').resolve()
        self.generated = self.output / 'generated' / ('synth' if synthesis else 'sim')
        self.clocks = _unique(specification.clocks, 'clock')
        self.instances = _unique(specification.socs, 'SoC')
        self.io = _unique(specification.io, 'I/O')
        if not self.clocks or not self.instances:
            raise ValueError('System requires at least one clock and SoC')
        if type(specification.comparative) is not bool:
            raise ValueError('comparative must be a boolean')
        generated_names = [f'{name}_{suffix}' for name in self.clocks for suffix in ('clk', 'n_rst')]
        generated_names += [f'{name}_{suffix}' for name in self.instances for suffix in DEBUG_PORTS]
        # SoC instance, I/O, clock and debug port names share prism_system's scope.
        top_names = generated_names + list(self.io) + list(self.instances)
        if len(set(top_names)) != len(top_names):
            repeated = sorted({name for name in top_names if top_names.count(name) > 1})
            raise ValueError('SoC instance, I/O and generated clock or debug port names collide: '
                             + ', '.join(repeated))
        self.layouts = {}
        self.tile_domains = {}
        self.device_domains = {}
        for name, soc in self.instances.items():
            if soc.clock not in self.clocks or soc.peripheral_clock not in self.clocks:
                raise ValueError(f'{name}: unknown CPU or peripheral clock')
            if any(domain not in self.clocks for domain in soc.tile_clocks):
                raise ValueError(f'{name}: unknown tile clock')
            if any(domain not in self.clocks for _, domain in soc.device_clocks):
                raise ValueError(f'{name}: unknown device clock')
            self.layouts[name] = Layout(soc.config,
                                       build_root=self.generated / name / 'layout')
            self.tile_domains[name] = tile_clock_domains(name, soc, self.layouts[name])
            self.device_domains[name] = device_clock_domains(name, soc, self.layouts[name])
            wrapper_names = {'clk', 'n_rst', 'peripheral_clk', 'peripheral_n_rst', 'tile_clk', 'tile_n_rst',
                             'private_clk', 'private_n_rst', 'RESTART_APPLICATION', 'board_n_rst', *DEBUG_PORTS,
                             'debug_bus', 'external_bus', 'system_i'}
            collisions = wrapper_names & self.layouts[name].assembly['peripheral_ports'].keys()
            if collisions:
                raise ValueError(f'{name}: SoC ports collide with system wrapper names: ' +
                                 ', '.join(sorted(collisions)))
        memory_names = [f'{name}_{pin}' for name, target in self.layouts.items() for pin in target.memory_ports]
        if set(memory_names) & set(top_names) or len(memory_names) != len(set(memory_names)):
            raise ValueError('External memory port names collide with system ports')
        top_names.extend(memory_names)
        from scripts.build.vendor import distinct, unit_names, write_renamed
        self.upstream_owners = distinct(self.layouts.values())
        self.include_dirs, self.upstream_files, self.upstream_units = [], [], set()
        if self.upstream_owners:
            # A bitstream records every imported build module as an input.
            first = self.upstream_owners[0]
            self.include_dirs = first.vendor_include_dirs
            self.upstream_files = [first.vendor_root / path for path in first.vendor_tree[2]]
        from scripts.build.system_platform import adc_routes, spi_input
        adapter_io, adapter_routes = adc_routes(self, board)
        for resource in adapter_io:
            if resource.name in self.io or resource.name in top_names:
                raise ValueError(f'{resource.name}: board adapter signal name collides')
            self.io[resource.name] = resource
        routes = [*specification.routes, *adapter_routes]
        # An IO without a declared width takes the width of its routed SoC ports.
        for name, resource in list(self.io.items()):
            if resource.width is None:
                widths = {self.layouts[route.soc].assembly['peripheral_ports'].get(route.port, {}).get('width')
                          for route in routes
                          if route.resource == name and route.soc in self.layouts}
                if len(widths) != 1 or None in widths:
                    raise ValueError(f'{name}: I/O width requires routed SoC ports of one width')
                self.io[name] = replace(resource, width=widths.pop())
        if specification.comparative:
            maps = list(map(software_map, self.layouts.values()))
            if any(value != maps[0] for value in maps[1:]):
                raise ValueError('Comparative systems require identical software-visible memory maps; '
                                 'use comparative=False for an explicitly heterogeneous map system')
        for name, resource in self.io.items():
            if resource.direction not in ('input', 'output') or type(resource.width) is not int or resource.width < 1:
                raise ValueError(f'{name}: I/O requires input/output direction and positive integer width')
            if resource.clock is not None and resource.clock not in self.clocks:
                raise ValueError(f'{name}: unknown I/O clock')
            if resource.direction == 'output' and resource.clock is None:
                raise ValueError(f'{name}: outputs require their driving peripheral clock')
        self.connections = {}
        drivers = set()
        for route in routes:
            if route.resource not in self.io or route.soc not in self.instances:
                raise ValueError(f'{route}: unknown resource or SoC')
            resource = self.io[route.resource]
            layout = self.layouts[route.soc]
            port = layout.assembly['peripheral_ports'].get(route.port)
            selected_ports = {p for d in layout.peripherals for p in d['connections'].values()}
            if route.port not in selected_ports or port is None:
                raise ValueError(f'{route.soc}.{route.port}: no selected peripheral exposes this port')
            if resource.direction != port['direction'] or resource.width != port['width']:
                raise ValueError(f'{route.soc}.{route.port}: incompatible resource direction or width')
            if resource.clock is not None and resource.clock != self.instances[route.soc].peripheral_clock:
                raise ValueError(f'{route.soc}.{route.port}: clock-domain crossing requires an explicit adapter')
            if resource.clock is None and not port.get('asynchronous_input', False):
                if spi_input(self, board, route.soc, route.port) is None:
                    raise ValueError(f'{route.soc}.{route.port}: asynchronous input has no reviewed synchronization contract; '
                                     'SPI board inputs require board.spi timing')
                resource = replace(resource, clock=self.instances[route.soc].peripheral_clock)
                self.io[route.resource] = resource
            target = (route.soc, route.port)
            if target in self.connections or (resource.direction == 'output' and route.resource in drivers):
                raise ValueError(f'{route.resource}: multiple drivers or duplicate SoC port routing')
            if resource.direction == 'output':
                drivers.add(route.resource)
            self.connections[target] = route.resource
        from scripts.build.system_uart import validate as validate_uart_bridges
        self.uart_bridges, self.uart_membership, bridge_sources, bridge_manifests = validate_uart_bridges(self)
        bridge_outputs = {record['spec'].tx for record in self.uart_bridges.values()}
        if any(route.resource in bridge_outputs for route in specification.routes):
            raise ValueError('UART bridge IO conflicts with direct routing')
        bridge_ports = [f'{name}_cold_n_rst' for name in self.uart_bridges]
        internal_names = [f'{name}_{suffix}_{i}' for name, record in self.uart_bridges.items()
                          for suffix in ('rx', 'tx') for i in range(len(record['spec'].targets))]
        internal_names += [f'{name}_{suffix}' for name in self.uart_bridges
                           for suffix in ('reset', 'target_rx', 'target_tx', 'valid', 'bridge')]
        internal_names += [f'{name}_{role}_release{suffix}' for name in self.uart_membership
                           for role in ('cpu', 'peripheral', *self.private_roles(name)) for suffix in ('', '_allow')]
        internal_names += [f'{name}_restart_sync' for name in self.uart_membership]
        occupied = top_names + list(self.io)
        if len(set(bridge_ports + internal_names)) != len(bridge_ports + internal_names) or set(bridge_ports + internal_names) & set(occupied):
            raise ValueError('UART bridge names collide with system ports or instances')
        drivers.update(record['spec'].tx for record in self.uart_bridges.values())
        if any(r.direction == 'output' and name not in drivers for name, r in self.io.items()):
            raise ValueError('Every declared output resource requires one driver')
        images = {'ram': ram_images or {}, 'rom': rom_images or {}}
        if synthesis and any(images.values()):
            raise ValueError('Hardware synthesis does not accept application images')
        if any(self.layouts[name].external_memory for name in images['ram'] if name in self.layouts):
            raise ValueError('External RAM images belong in the simulation controller')
        for kind, mapping in images.items():
            for name, image in mapping.items():
                if name not in self.instances or not Path(image).is_file():
                    raise ValueError(f'{kind} image: unknown SoC or missing file: {name}={image}')
        self.boot_services = {}
        if self.uart_bridges or any(layout.boot_service for layout in self.layouts.values()):
            if board is None:
                raise ValueError('Boot services require a board clock/routing declaration')
            if any((self.layouts[name].boot_service or name in self.uart_membership) and name in images['rom']
                   for name in self.instances):
                raise ValueError('A ROM image override conflicts with the selected immutable boot service')
            from scripts.build.system_boot import prepare
            self.boot_services = prepare(self, board)
        self.sources = [*bridge_sources]
        from scripts.build.system_uart import render as render_uart_bridges
        # Start with bridge wiring, then expose each clock, logical IO and debug boundary.
        declarations, body = render_uart_bridges(self)
        for clock in self.clocks:
            declarations += [f'input wire {clock}_clk, {clock}_n_rst']
        for name, resource in self.io.items():
            width = f'[{resource.width - 1}:0] ' if resource.width > 1 else ''
            declarations += [f'{resource.direction} wire {width}{name}']
        for name, layout in self.layouts.items():
            high_bit = ram_debug_width(layout) - 1
            declarations += [f'input wire [{high_bit}:0] {name}_dbg_addr',
                             f'input wire {name}_dbg_write', f'input wire [31:0] {name}_dbg_data_in',
                             f'output wire [31:0] {name}_dbg_data',
                             f'output wire {name}_halted']
        architecture_inputs = [] if self.architecture is None else self.architecture.inputs()
        record = {'comparative': specification.comparative, 'socs': [],
                  'merged_clocks': dict(specification.merged_clocks),
                  'uart_bridges': {name: {'targets': list(item['spec'].targets), 'protocol': item['protocol'],
                                         'inputs': {str(path): hashlib.sha256(path.read_bytes()).hexdigest()
                                                    for path in [*bridge_sources, *bridge_manifests, *architecture_inputs]}}
                                   for name, item in self.uart_bridges.items()}}
        for index, (name, soc) in enumerate(self.instances.items()):
            layout = self.layouts[name]
            soc_top = layout.components.entry(layout.assembly_path, 'soc')['top']
            rom_image = images['rom'].get(name) or self.boot_services.get(name, {}).get('image')
            ports = layout.assembly['peripheral_ports']
            ports = {**ports, **layout.memory_ports}
            port_decls = []
            for pin, port in ports.items():
                width = f"[{port['width'] - 1}:0] " if port['width'] > 1 else ''
                port_decls.append(f"{port['direction']} wire {width}{pin}")
            restart_port = ', input wire RESTART_APPLICATION' if name in self.uart_membership else ''
            restart_parameter = ', .ENABLE_APP_RESTART(1)' if name in self.uart_membership else ''
            # Bit h of ASYNC_TILES and of tile_clk/tile_n_rst serves hart h.
            domains = self.tile_domains[name]
            asynchronous = [domain != soc.clock for domain in domains]
            tile_port = (f', input wire [{len(domains) - 1}:0] tile_clk, tile_n_rst' if any(asynchronous) else '')
            tile_parameter = (f", .ASYNC_TILES({len(domains)}'b" +
                              ''.join(str(int(bit)) for bit in reversed(asynchronous)) + ')'
                              if any(asynchronous) else '')
            tile_connection = ('.tile_clk(tile_clk),.tile_n_rst(tile_n_rst)' if any(asynchronous)
                               else f".tile_clk({len(domains)}'b0),.tile_n_rst({len(domains)}'b0)")
            # Bit d of ASYNC_DEVICES and of private_clk/private_n_rst serves bank device d.
            device_domains = self.device_domains[name]
            private = [domain != soc.peripheral_clock for domain in device_domains]
            tile_port += (f', input wire [{len(private) - 1}:0] private_clk, private_n_rst' if any(private) else '')
            tile_parameter += (f", .ASYNC_DEVICES({len(private)}'b" +
                               ''.join(str(int(bit)) for bit in reversed(private)) + ')' if any(private) else '')
            tile_connection += (',.private_clk(private_clk),.private_n_rst(private_n_rst)' if any(private)
                                else f",.private_clk({max(1, len(private))}'b0),.private_n_rst({max(1, len(private))}'b0)")
            restart_connection = ('.RESTART_APPLICATION(RESTART_APPLICATION)' if name in self.uart_membership
                                  else ".RESTART_APPLICATION(1'b0)")
            # The peripheral-port line is empty for a SoC without peripheral ports.
            module_ports = _port_lines(
                f'input wire clk,n_rst,peripheral_clk,peripheral_n_rst,board_n_rst{restart_port}{tile_port}',
                'input wire [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] dbg_addr',
                'input wire dbg_write, input wire [31:0] dbg_data_in, output wire [31:0] dbg_data, output wire halted',
                ', '.join(port_decls))
            system_connections = _port_lines(
                '.clk(clk),.n_rst(n_rst),.peripheral_clk(peripheral_clk),.peripheral_n_rst(peripheral_n_rst),.board_n_rst(board_n_rst)',
                tile_connection,
                restart_connection,
                '.test_port(debug_bus),.halted(halted),.mmio(external_bus),.dbg_addr(dbg_addr)',
                '.dbg_write(dbg_write),.dbg_data_in(dbg_data_in),.dbg_data_out(dbg_data)',
                ".soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0)",
                ', '.join(f'.{pin}({pin})' for pin in ports))
            # Adapt the production SoC to scalar ports, image paths and inactive debug/external buses.
            wrapper = f'''`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "soc_config_pkg.vh"
module prism_instance_{name}({module_ports});
memory_port_if debug_bus(); mmio_if external_bus();
assign debug_bus.valid = 1'b0;
assign debug_bus.operation = memory_bus_pkg::MEMORY_READ;
assign debug_bus.address = '0;
assign debug_bus.write_data = '0;
assign debug_bus.byte_enable = '0;
assign external_bus.ready=1; assign external_bus.error=1; assign external_bus.read_data=0;
{soc_top} #(.MEM_INIT_FILE({json.dumps(str(Path(images['ram'][name]).resolve()) if name in images['ram'] else '')}),
.BOOT_ROM_INIT_FILE({json.dumps(str(Path(rom_image).resolve()) if rom_image else '')}),
.SEPARATE_BOARD_RESET(1),.ASYNC_PERIPHERALS({int(soc.clock != soc.peripheral_clock)}){tile_parameter}{restart_parameter}) system_i(
{system_connections});
endmodule
'''
            wrapper_path = self.generated / name / 'wrapper.sv'
            write_changed(wrapper_path, wrapper)
            # Preprocess each layout's Prism sources separately before namespacing their private
            # design units. References to upstream units use their names in this build.
            units = layout.synthesis_sources(wrapper=False, architecture=self.architecture)
            sources = [*units, wrapper_path]
            prism_sources = [path for path in sources if path not in layout.vendor_files]
            text = self.preprocess(prism_sources, layout.include_dirs, '-P')
            if layout.vendor_files:
                renamed = unit_names(self.check_upstream(name, sources, prism_sources, text),
                                     layout, self.upstream_owners)
                self.upstream_units.update(renamed.values())
                text = rename_units(text, {old: new for old, new in renamed.items() if old != new})
            protected = {'clk', 'n_rst', 'peripheral_clk', 'peripheral_n_rst', 'tile_clk', 'tile_n_rst',
                         'private_clk', 'private_n_rst', 'board_n_rst', 'RESTART_APPLICATION', *DEBUG_PORTS, *ports}
            translated, names = namespace(text, f'soc_{name}_', f'prism_instance_{name}', protected)
            destination = self.generated / name / 'isolated.sv'
            write_changed(destination, translated)
            self.sources.append(destination)
            cpu_reset, peripheral_reset = f'{soc.clock}_n_rst', f'{soc.peripheral_clock}_n_rst'
            tile_resets = {domain: f'{domain}_n_rst' for domain in domains}
            device_resets = {domain: f'{domain}_n_rst' for domain in device_domains}
            if name in self.uart_membership:
                membership = self.uart_membership[name]
                gate = f"!{membership['name']}_reset[{membership['index']}]"
                # Synchronize retained application validity into the CPU domain for ROM restart.
                body += [f'(* ASYNC_REG = "TRUE" *) logic [1:0] {name}_restart_sync = 0;',
                         f'always_ff @(posedge {soc.clock}_clk)',
                         f"    {name}_restart_sync <= {{{name}_restart_sync[0], {membership['name']}_valid[{membership['index']}]}};"]
                # Assert reset with the bridge gate; release after three local clock
                # edges. Each tile clock other than the CPU clock and each device clock
                # other than the peripheral clock gets its own chain.
                roles = [('cpu', soc.clock), ('peripheral', soc.peripheral_clock),
                         *self.private_roles(name).items()]
                for role, domain in roles:
                    signal = f'{name}_{role}_release'
                    body += [f'(* ASYNC_REG = "TRUE" *) logic [2:0] {signal};',
                             f'wire {signal}_allow = {domain}_n_rst && {gate};',
                             f'always_ff @(posedge {domain}_clk or negedge {signal}_allow)',
                             f"    if (!{signal}_allow) {signal} <= 0;",
                             f"    else {signal} <= {{{signal}[1:0], 1'b1}};"]
                cpu_reset, peripheral_reset = f'{name}_cpu_release[2]', f'{name}_peripheral_release[2]'
                tile_resets = {domain: cpu_reset if domain == soc.clock else f'{name}_tile_{domain}_release[2]'
                               for domain in domains}
                device_resets = {domain: peripheral_reset if domain == soc.peripheral_clock
                                 else f'{name}_device_{domain}_release[2]' for domain in device_domains}
            # Route selected resources; unconnected inputs take the declared idle value.
            links = [f'.clk({soc.clock}_clk)', f'.n_rst({cpu_reset})',
                   f'.peripheral_clk({soc.peripheral_clock}_clk)', f'.peripheral_n_rst({peripheral_reset})',
                   f'.board_n_rst({soc.peripheral_clock}_n_rst)',
                   *(f'.{port}({name}_{port})' for port in DEBUG_PORTS)]
            if any(asynchronous):
                links += ['.tile_clk({' + ', '.join(f'{domain}_clk' for domain in reversed(domains)) + '})',
                          '.tile_n_rst({' + ', '.join(tile_resets[domain] for domain in reversed(domains)) + '})']
            if any(private):
                links += ['.private_clk({' + ', '.join(f'{domain}_clk' for domain in reversed(device_domains)) + '})',
                          '.private_n_rst({' + ', '.join(device_resets[domain] for domain in reversed(device_domains)) + '})']
            if name in self.uart_membership:
                links.append(f'.RESTART_APPLICATION({name}_restart_sync[1])')
            for pin, port in layout.memory_ports.items():
                vector = f"[{port['width'] - 1}:0] " if port['width'] > 1 else ''
                declarations.append(f"{port['direction']} wire {vector}{name}_{pin}")
                links.append(f'.{pin}({name}_{pin})')
            for pin, port in layout.assembly['peripheral_ports'].items():
                signal = self.connections.get((name, pin), str(port.get('idle', 0)) if port['direction'] == 'input' else '')
                links.append(f'.{pin}({signal})')
            body.append(f"prism_instance_{name} {name}({', '.join(links)});")
            # An entry point can name files outside the component's general list.
            inputs = [*layout.files, *layout.manifests, *architecture_inputs, *units]
            if layout.multitile:
                for slot in layout.tile_records:
                    inputs.extend(map(Path, slot['sources']))
            record['socs'].append({'name': name, 'config': soc.config, 'isa': layout.isa, 'extensions': layout.extensions,
                                  **({'tiles': layout.tile_records} if layout.multitile else {}),
                                  'clock': soc.clock, 'peripheral_clock': soc.peripheral_clock,
                                  **({'tile_clocks': list(domains)} if soc.tile_clocks else {}),
                                  **({'device_clocks': dict(soc.device_clocks)} if soc.device_clocks else {}),
                                  'software_map': software_map(layout), 'namespace': names,
                                  'boot_service': self.boot_services.get(name),
                                  'inputs': {str(p): hashlib.sha256(p.read_bytes()).hexdigest()
                                            for p in dict.fromkeys(inputs) if p.suffix != '.py'},
                                  'generated_sha256': hashlib.sha256(translated.encode()).hexdigest(),
                                  'images': {kind: {'path': str(Path(mapping[name]).resolve()),
                                                  'sha256': hashlib.sha256(Path(mapping[name]).read_bytes()).hexdigest()}
                                            for kind, mapping in images.items() if name in mapping}})
        # The top contains only isolated SoC instances, bridge/reset logic and declared routes.
        top = self.generated / 'prism_system.sv'
        write_changed(top, 'module prism_system(\n' + ',\n'.join(declarations) + '\n);\n' + '\n'.join(body) + '\nendmodule\n')
        self.sources.append(top)
        if self.upstream_owners:
            # Compare upstream names with the names that the other sources compile under.
            self.check_units('\n'.join(path.read_text('latin-1') for path in self.sources))
            self.sources = [*first.vendor_files, *write_renamed(
                self.generated, self.upstream_owners, self.preprocess, self.upstream_flags()), *self.sources]
        write_changed(self.generated / 'manifest.json', json.dumps(record, indent=2) + '\n')

    def component_sources(self, components, path, entry):
        """Return a bridge or adapter entry's sources, with the board architecture's memory primitives."""
        sources = components.sources(path, entry)
        if self.architecture is None:
            return sources
        return self.architecture.sources(sources, memory_primitives.supplied(components))

    def private_roles(self, name):
        """Map reset-release roles of name to the tile and device clocks that need their own chain."""
        soc = self.instances[name]
        roles = {f'tile_{domain}': domain for domain in self.tile_domains[name] if domain != soc.clock}
        roles.update({f'device_{domain}': domain for domain in self.device_domains[name]
                      if domain != soc.peripheral_clock})
        return roles

    def preprocess(self, sources, include_dirs, *flags):
        """Return sources as Verilator preprocesses them with this build's defines."""
        command = [os.environ.get('VERILATOR', 'verilator'), '-E', *flags,
                   *(['-DSYNTHESIS', '-UVERILATOR'] if self.synthesis else []),
                   *['-I' + str(d) for d in include_dirs], *map(str, sources)]
        return subprocess.run(command, cwd=ROOT, text=True, errors='surrogateescape',
                              capture_output=True, check=True).stdout

    def upstream_flags(self):
        """Simulation, lint and the inventory use --timing, which defines VERILATOR_TIMING."""
        return () if self.synthesis else ('--timing',)

    def check_upstream(self, name, sources, prism_sources, prism_text):
        """Return a SoC's upstream units and reject a SoC that separate compilation would change."""
        layout = self.layouts[name]
        return upstream_units(
            self.preprocess, name, layout.vendor_files, layout.vendor_include_dirs, layout.vendor_root,
            sources, prism_sources, prism_text, layout.include_dirs, ['-P', *self.upstream_flags()])

    def check_units(self, text):
        """Reject Prism text that declares an upstream unit, because either could replace the other."""
        check_units(self.upstream_units, text)

    def verilator_flags(self):
        return ['-I' + str(directory) for directory in self.include_dirs]


SYSTEM_NAME = set('abcdefghijklmnopqrstuvwxyz0123456789_-')


def merge_clocks(system, board):
    """Collapse the clock domains that the board drives at one rate into the first of them.

    Parts that share a domain connect without a clock crossing. A memory
    controller generates its SoC's clock itself, so that domain never merges
    with a board clock of the same rate.
    """
    controller = next((soc.clock for soc in system.socs if board.memory and soc.name == board.memory.soc), None)
    kept, merged = {}, {}
    for source in board.clocks:
        if source.domain != controller:
            first = kept.setdefault(source.mhz, source.domain)
            if first != source.domain:
                merged[source.domain] = first
    if not merged:
        return system, board

    def domain(name):
        return merged.get(name, name)
    system = replace(
        system,
        merged_clocks=tuple(merged.items()),
        clocks=tuple(clock for clock in system.clocks if clock.name not in merged),
        io=tuple(replace(io, clock=domain(io.clock)) for io in system.io),
        socs=tuple(replace(soc, clock=domain(soc.clock), peripheral_clock=domain(soc.peripheral_clock),
                           tile_clocks=tuple(map(domain, soc.tile_clocks)),
                           device_clocks=tuple((device, domain(name)) for device, name in soc.device_clocks))
                   for soc in system.socs))
    board = replace(board, clocks=tuple(source for source in board.clocks if source.domain not in merged))
    return system, board


def load_system(path):
    """Read a system manifest into (name, System, Board, files read parent first).

    Pins name a net, a bridge's <bridge>.rx/.tx, or a SoC endpoint
    <instance>.<port>. Each SoC endpoint used by a pin becomes one IO named
    <instance>_<port> with one Route. Distinct endpoints require distinct IO names.
    The IO width comes from the SoC port. Bridge signals become <bridge>_rx and
    <bridge>_tx. Output IOs take their driving SoC's peripheral clock.
    Inputs are asynchronous unless a net names a sample_clock or board.spi
    supplies the return timing contract. board.adc adds the coherent
    sample/control bundle when SystemLayout resolves ports. merge_clocks
    collapses domains of one rate, so the result names only the kept domains.
    """
    from scripts.build import manifests
    from scripts.build.system_platform import ADC, SPI, Board, ClockSource, MemoryBinding, Pin
    path = Path(path).resolve()
    data, files = manifests.load_inherited(path, manifests.SYSTEM, manifests.SYSTEM_PATHS,
                                           ('socs', 'nets', 'uart_bridges', 'board.pins', 'board.spi'))

    def fail(message):
        raise ValueError(f'{path}: {message}')

    def text(value, label):
        if not isinstance(value, str) or not value:
            fail(f'{label} must be a nonempty string')
        return value

    name = data.get('name')
    if not isinstance(name, str) or not name or not set(name) <= SYSTEM_NAME:
        fail('name must contain lowercase letters, digits, underscores or hyphens')
    clocks = data.get('clocks', {})
    if not clocks:
        fail('[clocks] must name at least one clock domain')
    for domain, mhz in clocks.items():
        if not manifests.positive_number(mhz):
            fail(f'clocks.{domain} must be a positive number of MHz')
    instances = {}
    for instance, entry in data.get('socs', {}).items():
        manifest = text(entry.get('manifest'), f'socs.{instance}.manifest')
        if not Path(manifest).is_file():
            fail(f'socs.{instance}.manifest names a missing SoC manifest: {manifest}')
        tile_clocks = entry.get('tile_clocks', [])
        if 'tile_clocks' in entry and (not isinstance(tile_clocks, list) or not tile_clocks or
                                       not all(isinstance(domain, str) for domain in tile_clocks)):
            fail(f'socs.{instance}.tile_clocks must list one clock domain name per tile slot')
        for domain in tile_clocks:
            if domain not in clocks:
                fail(f'socs.{instance}.tile_clocks names {domain!r}, which is not a domain in [clocks]')
        device_clocks = entry.get('device_clocks', {})
        for device, domain in device_clocks.items():
            if not isinstance(domain, str) or domain not in clocks:
                fail(f'socs.{instance}.device_clocks.{device} names {domain!r}, which is not a domain in [clocks]')
        for key in ('clock', 'peripheral_clock'):
            domain = text(entry.get(key), f'socs.{instance}.{key}')
            if domain not in clocks:
                fail(f'socs.{instance}.{key} names {domain!r}, which is not a domain in [clocks]')
        instances[instance] = SoC(instance, manifest, entry['clock'], entry['peripheral_clock'],
                                  tuple(tile_clocks), tuple(device_clocks.items()))
    if not instances:
        fail('[socs] must declare at least one SoC instance')
    io, routes, endpoints = {}, [], {}

    def add(resource):
        if resource.name in io:
            fail(f'{resource.name}: logical signal name is declared twice')
        io[resource.name] = resource

    def endpoint(value, label):
        instance, dot, port = text(value, label).partition('.')
        if not dot or not port or instance not in instances:
            fail(f'{label}: expected <instance>.<port> naming a SoC in [socs], got {value!r}')
        return instance, port

    bridges = []
    for bridge, entry in data.get('uart_bridges', {}).items():
        component = text(entry.get('component'), f'uart_bridges.{bridge}.component')
        targets = entry.get('targets')
        if not isinstance(targets, list) or not targets or not all(isinstance(t, str) for t in targets):
            fail(f'uart_bridges.{bridge}.targets must list SoC instance names')
        if bridge in instances:
            fail(f'uart_bridges.{bridge}: bridge and SoC instance names must differ')
        # system_uart.validate requires every member to share this peripheral clock.
        clock = instances[targets[0]].peripheral_clock if targets[0] in instances else None
        add(IO(f'{bridge}_rx', 'input'))
        add(IO(f'{bridge}_tx', 'output', clock=clock))
        bridges.append(UARTBridge(bridge, f'{bridge}_rx', f'{bridge}_tx', tuple(targets), component))
    nets = data.get('nets', {})
    for net, entry in nets.items():
        direction, width = entry.get('direction'), entry.get('width', 1)
        if direction == 'input':
            if 'from' in entry:
                fail(f'nets.{net}: an input net lists its receivers in to')
            receivers = entry.get('to')
            if not isinstance(receivers, list) or not receivers:
                fail(f'nets.{net}.to must list <instance>.<port> receivers')
            sample = entry.get('sample_clock')
            if sample is not None and (not isinstance(sample, str) or sample not in clocks):
                fail(f'nets.{net}.sample_clock must name a domain in [clocks]')
            add(IO(net, 'input', width, sample))
            routes += [Route(net, *endpoint(receiver, f'nets.{net}.to')) for receiver in receivers]
        elif direction == 'output':
            if 'to' in entry or 'sample_clock' in entry:
                fail(f'nets.{net}: an output net names one driver in from')
            instance, port = endpoint(entry.get('from'), f'nets.{net}.from')
            add(IO(net, 'output', width, instances[instance].peripheral_clock))
            routes.append(Route(net, instance, port))
        else:
            fail(f'nets.{net}.direction must be "input" or "output"')
    board = data.get('board')
    if board is None:
        fail('[board] must name the platform')
    pins = []
    for resource, entry in board.get('pins', {}).items():
        signals = {}
        for kind in ('input', 'output', 'enable', 'drive_low'):
            if kind not in entry:
                continue
            label = f'board.pins.{resource}.{kind}'
            value = text(entry[kind], label)
            expected = 'input' if kind == 'input' else 'output'
            owner, _, port = value.partition('.')
            if value in nets:
                signal = value
            elif any(bridge.name == owner for bridge in bridges) and port in ('rx', 'tx'):
                signal = f'{owner}_{port}'
            else:
                instance, port = endpoint(value, label)
                signal = f'{instance}_{port}'
                previous = endpoints.get(signal)
                if previous is None:
                    add(IO(signal, expected, None,
                           None if expected == 'input' else instances[instance].peripheral_clock))
                    endpoints[signal] = value
                    routes.append(Route(signal, instance, port))
                elif previous != value:
                    fail(f'{label}: endpoints {previous} and {value} both generate logical signal {signal}')
            if io[signal].direction != expected:
                fail(f'{label}: {value} is an {io[signal].direction}')
            signals[kind] = signal
        physical = text(entry.get('resource', resource), f'board.pins.{resource}.resource')
        pins.append(Pin(physical, **signals, **{key: entry[key] for key in ('bit', 'source_bit', 'width')
                                                if key in entry}))
    spi = []
    for controller, entry in board.get('spi', {}).items():
        soc, peripheral = endpoint(controller, 'board.spi')
        if 'input_delay_ns' not in entry:
            fail(f'board.spi.{controller}.input_delay_ns requires a device and trace delay budget')
        spi.append(SPI(soc, peripheral, entry.get('min_divider', 1), entry['input_delay_ns']))
    adc = None
    if 'adc' in board:
        entry = board['adc']
        soc, peripheral = endpoint(entry.get('peripheral'), 'board.adc.peripheral')
        adc = ADC(text(entry.get('resource'), 'board.adc.resource'), soc, peripheral)
    system = System(socs=tuple(instances.values()), clocks=tuple(Clock(domain) for domain in clocks),
                    io=tuple(io.values()), routes=tuple(routes), comparative=data.get('comparative', True),
                    uart_bridges=tuple(bridges))
    memory = None
    if 'memory' in board:
        entry = board['memory']
        memory = MemoryBinding(text(entry.get('soc'), 'board.memory.soc'),
                               text(entry.get('controller'), 'board.memory.controller'))
        if memory.soc not in instances:
            fail(f'board.memory.soc names {memory.soc!r}, which is not an instance in [socs]')
    board = Board(text(board.get('platform'), 'board.platform'),
                  tuple(ClockSource(domain, mhz) for domain, mhz in clocks.items()), tuple(pins), tuple(spi), adc, memory)
    system, board = merge_clocks(system, board)
    return name, system, board, files
