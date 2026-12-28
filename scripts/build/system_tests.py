"""Prepare images and bind a system manifest to tracked assembly benches.

Hardware stimulus and assertions live in testbench/system. This runner maps the
public generated ports to that fixture, builds its program inputs, selects the
applicable cases and relays their PASS/FAIL through make sim.
"""
from dataclasses import replace
import json
import os
from pathlib import Path
import zlib

from scripts.build import artifacts
from scripts.build import bench_cases
from scripts.build import isa
from scripts.build import simulators
from scripts.build import vendor
from scripts.build.component_tests import missing
from scripts.build.layout import Layout
from scripts.build.software import runtime_profile, service_uart
from scripts.build.system import SystemLayout, load_system, ram_debug_width

ROOT = Path(__file__).resolve().parents[2]
BENCH = ROOT / 'testbench/system'
TOP = 'prism_system_tb'
# A system that matches no other case runs reset.
CASES = ('composition', 'uart', 'bridge', 'reset')


def gpio_ports(layout):
    """Return the software GPIO's connected input, output and enable names."""
    devices = [device for device in layout.peripherals
               if device['data'].get('interfaces', {}).get('software') == 'prism_gpio_registers_v1'
               and device['base'] == layout.memory['mmio']['regions'].get('gpio_a', {}).get('base')]
    if len(devices) != 1:
        return None
    ports = devices[0]['connections']
    return tuple(ports.get(name) for name in ('gpio_in', 'gpio_out', 'gpio_oe'))


def uart_ports(layout):
    if getattr(layout, 'boot_service_config', None):
        device = service_uart(layout)
        if device is None:
            return None
        pins = layout.boot_service_config['uart']
        return tuple(device['connections'].get(pins.get(role)) for role in ('rx', 'tx'))
    devices = [device for device in layout.peripherals
               if device['data'].get('interfaces', {}).get('software') == 'prism_uart_registers_v1'
               and device['base'] == layout.memory['mmio']['regions'].get('uart', {}).get('base')]
    if len(devices) != 1:
        return None
    ports = devices[0]['connections']
    return ports.get('rx'), ports.get('tx')


def broadcast_layout(layout):
    """Return the memory and console settings embedded in the shared restart image."""
    bank = service_uart(layout)
    if bank is None or not all(uart_ports(layout)):
        return None
    runtime = layout.boot_service.parent / layout.boot_service_config['runtime']
    stack = runtime_profile(layout, runtime)['stack_bytes']
    storage = tuple(layout.memory[key] for key in ('rom_base', 'rom_bytes', 'ram_base', 'ram_bytes'))
    return storage, layout.software_target['hart_count'], stack, bank['base']


def cases(spec, layouts, board):
    """Select fixture cases from installed contracts and explicit logical routes."""
    connected = {(route.soc, route.port): route.resource for route in spec.routes}
    result = []
    if any(target.external_memory for target in layouts.values()):
        # The reset fixture checks halt with the controller idle. The execution
        # fixtures require preloaded RAM or a physical debug observation port.
        return ['reset']
    gpio = {name: gpio_ports(layout) for name, layout in layouts.items()}
    if all(ports and all((name, port) in connected for port in ports)
           and not layouts[name].boot_service for name, ports in gpio.items()):
        inputs = {connected[name, ports[0]] for name, ports in gpio.items()}
        outputs = [connected[name, port] for name, ports in gpio.items() for port in ports[1:]]
        if len(inputs) == 1 and len(set(outputs)) == 2 * len(layouts):
            result.append('composition')
    frequencies = {clock.domain: clock.mhz for clock in board.clocks}
    if len(spec.socs) == 2 and all(frequencies[soc.peripheral_clock] == 100 for soc in spec.socs):
        if len(spec.uart_bridges) == 1 and set(spec.uart_bridges[0].targets) == set(layouts):
            first = layouts[spec.uart_bridges[0].targets[0]]
            images = {broadcast_layout(layout) for layout in layouts.values()}
            compatible = len(images) == 1 and None not in images and all(
                first.extensions & ~layout.extensions == 0 for layout in layouts.values())
            march = first.software_target['compiler']['march']
            if compatible and 'zicsr' in isa.implied_extensions(isa.parse(march)):
                result.append('bridge')
        elif not spec.uart_bridges and all(layout.boot_service for layout in layouts.values()):
            ports = {name: uart_ports(layout) for name, layout in layouts.items()}
            if all(pair and all((name, port) in connected for port in pair) for name, pair in ports.items()):
                routes = [connected[name, port] for name, pair in ports.items() for port in pair]
                if len(set(routes)) == 4 and spec.socs[0].peripheral_clock == spec.socs[1].peripheral_clock:
                    result.append('uart')
    return result or ['reset']


def bindings(selected, destination, case="reset"):
    """Generate only DUT port bindings; stimulus and checks stay in tracked SV."""
    domains = {name: index for index, name in enumerate(selected.clocks)}
    order = next(iter(selected.uart_bridges.values()))['spec'].targets if case == 'bridge' else selected.instances
    indices = {name: index for index, name in enumerate(order)}
    links = []
    for name, index in domains.items():
        links += [(name + '_clk', f'clocks[{index}]'), (name + '_n_rst', 'n_rst')]
    for name, index in indices.items():
        address_width = ram_debug_width(selected.layouts[name])
        links += [(name + '_dbg_addr', f"{address_width}'(debug_address)"),
                  (name + '_dbg_write', "1'b0"), (name + '_dbg_data_in', "'0"),
                  (name + '_dbg_data', f'debug_data[{index}]'),
                  (name + '_halted', f'halted[{index}]')]
    signals = {}
    for name, layout in selected.layouts.items():
        index = indices[name]
        for pin, port in layout.memory_ports.items():
            links.append((f'{name}_{pin}', "'0" if port['direction'] == 'input' else ''))
        gpio = gpio_ports(layout)
        uart = uart_ports(layout)
        for ports, values in ((gpio, ('shared_input', f'outputs[{index}]', f'enables[{index}]')),
                              (uart, (f'rx[{index}]', f'tx[{index}]'))):
            if ports:
                for port, value in zip(ports, values):
                    resource = selected.connections.get((name, port))
                    if resource:
                        signals[resource] = value
    for name, record in selected.uart_bridges.items():
        links.append((name + '_cold_n_rst', 'cold_n_rst'))
        signals[record['spec'].rx] = 'host_rx'
        signals[record['spec'].tx] = 'host_tx'
    for name, resource in selected.io.items():
        value = signals.get(name, "'0" if resource.direction == 'input' else '')
        links.append((name, value))
    text = 'prism_system dut(\n' + ',\n'.join(f'    .{port}({value})' for port, value in links) + '\n);\n'
    destination.write_text(text)
    return destination


def composition_images(spec, layouts, directory):
    from scripts.build_image import build, word_image
    roms, rams = {}, {}
    for index, soc in enumerate(spec.socs):
        layout = layouts[soc.name]
        addend = index * index + 3 * index + 3
        enable = (128 >> (index % 8)) | (1 << (index % 8))
        rom, ram = directory / f'{soc.name}-rom.mem', directory / f'{soc.name}-ram.mem'
        build(BENCH / 'composition.S', rom, 'rom', [f'ADDEND={addend}', f'ENABLE={enable}'],
              march=layout.software_target['compiler']['march'], selected_layout=layout)
        ram.write_text(word_image((((index + 1) * 17) & 255).to_bytes(4, 'little'),
                                  layout.memory['ram_bytes'], 0))
        roms[soc.name], rams[soc.name] = rom, ram
    return roms, rams


def application_images(selected, directory, case):
    from scripts.firmware import build
    args = []
    names = list(next(iter(selected.uart_bridges.values()))['spec'].targets if case == 'bridge' else selected.layouts)
    for index, name in enumerate(names):
        output = directory / f'app{index}'
        source = BENCH / 'restart.c' if case == 'bridge' else ROOT / 'verification/uart_loader_app.c'
        defines = [f'APP_TAG={65 + index}', f'INITIAL_VALUE={0x13579bdf + index}u']
        if case == 'bridge':
            # Broadcast uses the first target's ABI and map for both applications.
            layout = selected.layouts[names[0]]
            # Each SoC keeps its own boot service across the shared restart.
            rom = Path(selected.boot_services[name]['metadata']).parent / 'program.bin'
            word = int.from_bytes(rom.read_bytes()[4:8], 'little')
            args.append(f'+ROM_WORD{index}={word:08x}')
        else:
            layout = selected.layouts[name]
        build('app', output, source, defines=defines, selected_layout=layout)
        data = (output / 'program.bin').read_bytes()
        image = output / 'bytes.hex'
        image.write_text(''.join(f'{byte:02x}\n' for byte in data))
        args += [f'+IMAGE{index}={image}', f'+SIZE{index}={len(data)}', f'+CRC{index}={zlib.crc32(data):x}']
    return args


def run_system_components(selected, output, action):
    from scripts.build.component_tests import run_component
    tested = set()
    for bridge in selected.uart_bridges.values():
        manifest = bridge['manifest']
        if manifest not in tested:
            run_component(manifest, output / manifest.parent.name, action)
            print(f'PASS sim {manifest}', flush=True)
            tested.add(manifest)


def run(manifest, output, action):
    """Run the bridge components and system cases; each SoC manifest runs its own suite."""
    inputs = test_inputs(manifest, output, action)
    if inputs is None:
        return
    spec, board, layouts = inputs
    applicable = cases(spec, layouts, board)
    for case in CASES[:-1]:
        if case not in applicable:
            print(f'SKIP prism_system_tb CASE={case}: routes, services, clocks or ISA do not match its fixture', flush=True)
    run_cases(spec, layouts, board, applicable, output, action, suite=True)


def test_inputs(manifest, output, action):
    _, spec, board, _ = load_system(manifest)
    absent = missing(['verilator', 'riscv-gcc'], f'sim {manifest}')
    absent.extend(vendor.missing_for_socs(soc.config for soc in spec.socs))
    if absent:
        action.record['skipped'] = absent
        print(f'SKIP prism_system_tb {manifest}: ' + '; '.join(absent), flush=True)
        return None
    # The SoC's own build directory lets a selected SoC record reuse the models
    # that make sim <SoC manifest> built; SystemLayout composes from private copies.
    layouts = {soc.name: Layout(soc.config) for soc in spec.socs}
    return spec, board, layouts


def run_selection(manifest, output, action, values):
    from scripts.build.component_tests import component_targets, soc_targets
    from scripts.build.objects import simulation_bench
    inputs = test_inputs(manifest, output, action)
    if inputs is None:
        return
    spec, board, layouts = inputs
    applicable = cases(spec, layouts, board)
    top = TOP

    def run(output, action, values, case_name=None):
        bench_cases.reject_options(values, bench_cases.SV_OPTIONS, top,
                                   'Use BENCH or CASE to choose a SoC record that accepts these variables')
        selected = [case for case in applicable if case_name in (None, case)]
        run_cases(spec, layouts, board, selected, output, action)

    targets = [bench_cases.BenchTarget(top, BENCH / f'{top}.sv', tuple(applicable), run)]
    selector = values.get('BENCH')
    description = None
    if selector is not None and selector.suffix == '.toml':
        description = simulation_bench(selector, None)
        selector = description.source
    tested = set()
    for layout in layouts.values():
        if layout.config_path not in tested:
            targets.extend(soc_targets(layout, context=str(layout.config_path), description=description))
            tested.add(layout.config_path)
    for component in dict.fromkeys((ROOT / bridge.component).resolve() for bridge in spec.uart_bridges):
        targets.extend(replace(target, context=str(component))
                       for target in component_targets(component, output / 'components' / component.parent.name,
                                                       description=description))
    case_name = values.get('CASE')
    target = bench_cases.find_target(targets, selector, case_name)
    target.run(output / target.name, action, values, case_name)


def run_cases(spec, layouts, board, applicable, output, action, *, suite=False):
    with artifacts.session():
        for case in applicable:
            directory = output / case
            directory.mkdir(parents=True, exist_ok=True)
            roms, rams = composition_images(spec, layouts, directory) if case == 'composition' else ({}, {})
            selected = SystemLayout(spec, output=directory, board=board, rom_images=roms, ram_images=rams)
            if suite and case == applicable[0]:
                run_system_components(selected, output / 'components', action)
                from scripts.build.test_inventory import report_system
                warnings = report_system(selected, output / 'inventory')
                action.record.setdefault('coverage_warnings', []).extend(warnings)
            binding = bindings(selected, directory / 'prism_system_bindings.svh', case)
            domains = list(selected.clocks)
            host = domains.index(spec.socs[0].peripheral_clock)
            plusargs = [f'+CLOCK{i}_HALF_NS={500 / clock.mhz:.12g}' for i, clock in enumerate(board.clocks)]
            if case in ('uart', 'bridge'):
                plusargs += application_images(selected, directory, case)
            model = artifacts.store().bind(directory / 'model', generated=True)
            model.mkdir(parents=True, exist_ok=True)
            waivers = sorted({warning for layout in layouts.values() for warning in layout.core.get('lint_waivers', [])})
            command = [os.environ.get('VERILATOR', 'verilator'), '--binary', '--timing', '--assert',
                       '-Wno-WIDTH', *['-Wno-' + warning for warning in waivers],
                       '--timescale-override', '1ns/1ps', '--build-jobs', str(artifacts.verilator_jobs()),
                       *artifacts.compiler_flags(),
                       '--top-module', 'prism_system_tb',
                       f'-GCASE="{case}"', f'-GCOUNT={len(spec.socs)}', f'-GCLOCK_COUNT={len(domains)}',
                       f'-GHOST_CLOCK={host}',
                       f'-GIMAGE_BYTES={max(layout.memory["ram_bytes"] for layout in layouts.values())}',
                       *selected.verilator_flags(), '-I' + str(directory), '-I' + str(BENCH),
                       '--Mdir', str(model), '-o', 'simulate',
                       *map(str, selected.sources), str(BENCH / 'prism_system_tb.sv')]
            # A new upstream header can take the place of one that the saved model read.
            inputs = [*selected.sources, *selected.upstream_files, binding, *BENCH.glob('*.svh')]
            action.record['commands'].append({'argv': command, 'cwd': str(ROOT)})
            artifacts.compile_model(command, directory / 'compile.log', inputs=inputs)
            simulation = [str(model / 'simulate'), *plusargs]
            action.record['commands'].append({'argv': simulation, 'cwd': str(directory)})
            artifacts.execute(simulation, directory / 'simulate.log', cwd=directory, timeout=900)
            text = (directory / 'simulate.log').read_text()
            if not simulators.pass_seen(text, f'{TOP} CASE={case}'):
                raise RuntimeError(f'{TOP} CASE={case}: missing PASS for this case, see {directory / "simulate.log"}')
            print(text, end='', flush=True)
    action.record['cases'] = applicable


def run_platform(output, trials):
    """Render the board clock trials and run their tracked UNISIM bench."""
    from scripts.gate_level import glbl_source
    from scripts.build.system_platform import render_board
    absent = missing(['verilator', 'vivado'], 'prism_system_fpga_tb')
    if absent:
        print('SKIP prism_system_fpga_tb: ' + '; '.join(absent), flush=True)
        return
    vivado = os.environ.get('XILINX_VIVADO')
    glbl = Path(vivado) / 'data/verilog/src/glbl.v' if vivado else glbl_source()
    with artifacts.session():
        for trial, manifest in trials:
            directory = output / trial
            directory.mkdir(parents=True, exist_ok=True)
            _, spec, board, _ = load_system(manifest)
            selected = SystemLayout(spec, output=directory, synthesis=True, board=board)
            rendered = render_board(selected, board)
            binding = directory / 'prism_system_board_bindings.svh'
            binding.write_text('\n'.join(
                f'assign clocks[{i}] = dut.domain_{clock.name}_clk;\n'
                f'assign resets[{i}] = dut.domain_{clock.name}_n_rst;'
                for i, clock in enumerate(spec.clocks)) + '\n')
            debug_widths = [arg for name in ('left', 'right') for arg in
                            ('-d', f'{name.upper()}_DEBUG_ADDR_W={ram_debug_width(selected.layouts[name])}')]
            reset = ['-d', f'PERIPHERAL_RESET={spec.socs[0].peripheral_clock}_n_rst']
            commands = [
                ('compile', [os.environ.get('XVLOG', 'xvlog'), '-sv', *debug_widths, *reset, '-i', str(directory),
                             str(rendered['source']), str(BENCH / 'prism_system_observation.sv'),
                             str(BENCH / 'prism_system_fpga_tb.sv'), str(glbl)]),
                ('elaborate', [os.environ.get('XELAB', 'xelab'), '-mt', 'off', '--O0', '-L', 'unisims_ver',
                               'prism_system_fpga_tb', 'glbl', '--timescale', '1ns/1ps',
                               '-generic_top', f'CLOCK_COUNT={len(spec.clocks)}', '-s', 'board_snapshot']),
                ('simulate', [os.environ.get('XSIM', 'xsim'), 'board_snapshot', '-R',
                              *[arg for i, clock in enumerate(board.clocks)
                                for arg in ('-testplusarg', f'CLOCK{i}_PERIOD_NS={1000 / clock.mhz:.12g}')]])]
            for stage, command in commands:
                (directory / f'{stage}.command.json').write_text(json.dumps(command, indent=2) + '\n')
                artifacts.execute(command, directory / f'{stage}.log', cwd=directory, timeout=240)
            text = (directory / 'simulate.log').read_text()
            if not simulators.pass_seen(text, 'prism_system_fpga_tb'):
                raise RuntimeError(f'prism_system_fpga_tb: missing PASS; see {directory / "simulate.log"}')
            artifacts.emit_bench_skips(text)
            print(f'PASS prism_system_fpga_tb trial={trial}', flush=True)
