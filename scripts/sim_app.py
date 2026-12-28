"""Simulate an application ELF through the selected SoC's boot service.

Run: make sim SOC.toml APP=FILE [EXPECT=TEXT] [TIMEOUT_MS=N] (workflow.py calls simulate()).
The CPU runs at the SoC's target_clock_mhz and peripherals at Layout.peripheral_hz.
Validates the upload image and restart contract, preloads the image into RAM,
builds the boot service and a Verilator model of testbench/soc/system_tb.sv, and
writes simulate.log (UART transcript) and simulation.json to the output
directory. EXPECT matches a UART transcript suffix; expected output levels
gate completion. Without EXPECT, debug halt completes the run (WFI with interrupts
masked). Optional Python arguments bind pin loopbacks, expected output levels
and a triggered UART RX byte."""
import json
import os
from pathlib import Path
import subprocess
import sys

from scripts.build import cache_analysis, performance
from scripts.build.bench_bindings import role_pins, roles
from scripts.build.software import boot_service, runtime_profile
from scripts.firmware import build, word_image
from scripts.uart_upload import load_image
from scripts.build.artifacts import MODEL_WARNINGS, compile_model, compiler_flags, execute as run_command, session, verilator_jobs

ROOT = Path(__file__).resolve().parents[1]


def prepare(layout, app, output, *, loopbacks=None, pin_expectations=None):
    """Validate the upload ELF and emit RAM preload plus production-SoC port bindings."""
    service = boot_service(layout)
    profile = runtime_profile(layout, service['runtime'])
    if service['transport'] != 'prism_uart_loader_v3':
        raise ValueError('Application simulation requires prism_uart_loader_v3')
    if layout.assembly.get('interfaces', {}).get('application_restart') != 'prism_rv32_rom_restart_v2':
        raise ValueError('Application simulation requires prism_rv32_rom_restart_v2')
    app = Path(app).resolve()
    if app.read_bytes()[:4] != b'\x7fELF':
        raise ValueError('--app requires the UART-uploadable application ELF')
    capacity = layout.memory['ram_bytes'] - profile['stack_bytes'] * layout.software_target['hart_count']
    try:
        image = load_image(app, layout.memory['ram_base'], capacity)
    except ValueError as error:
        raise ValueError(f'{app}: incompatible with SoC {layout.name}: {error}') from error
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    ram = output / 'application.mem'
    preload_bytes = len(image) if layout.external_memory else layout.memory['ram_bytes']
    ram.write_text(word_image(image, preload_bytes, 0))
    prepare_instance(layout, output, loopbacks=loopbacks, pin_expectations=pin_expectations)
    return ram


def output_parameters(ports, expectations):
    """Pack expected pin levels in the same manifest order as the port bindings."""
    bits = 0
    mask = 0
    value = 0
    for name, port in ports.items():
        if port['direction'] == 'output':
            if name in expectations:
                mask |= ((1 << port['width']) - 1) << bits
                value |= expectations[name] << bits
            bits += port['width']
    bits = max(1, bits)
    return {'APP_OUTPUT_BITS': bits, 'APP_OUTPUT_MASK': f"{bits}'h{mask:x}",
            'APP_OUTPUT_VALUE': f"{bits}'h{value:x}"}


def application_loopbacks(layout):
    """Resolve the interrupt application's loopbacks through the selected bench roles."""
    names = dict(role_pins(roles(layout)))
    pairs = {'gpio_in': ('gpio_out', 'gpio_oe'), 'spi_miso': ('spi_mosi',)}
    return {names.get(pin, pin): tuple(names.get(source, source) for source in outputs)
            for pin, outputs in pairs.items()}


def prepare_instance(layout, output, *, loopbacks=None, pin_expectations=None):
    """Bind a SoC with optional input loopbacks and expected output levels.

    A loopback maps an input name to output names ANDed together, such as a
    GPIO output and its enable. Expected outputs gate application completion.
    """
    service = boot_service(layout)
    ports = layout.assembly['peripheral_ports']
    uart = service['logical_ports']
    if (ports[uart['rx']]['direction'], ports[uart['rx']]['width'],
            ports[uart['tx']]['direction'], ports[uart['tx']]['width']) != ('input', 1, 'output', 1):
        raise ValueError('Application simulation requires one-bit UART input/output ports')
    loopbacks = loopbacks or {}
    pin_expectations = pin_expectations or {}
    for name, sources in loopbacks.items():
        if name not in ports or ports[name]['direction'] != 'input' or name == uart['rx']:
            raise ValueError(f'{name}: loopback requires a non-UART input')
        if not isinstance(sources, (tuple, list)) or not sources:
            raise ValueError(f'{name}: loopback requires output names')
        for source in sources:
            if (source not in ports or ports[source]['direction'] != 'output' or
                    ports[source]['width'] != ports[name]['width']):
                raise ValueError(f'{name}: loopback outputs must have matching widths')
    for name, value in pin_expectations.items():
        if name not in ports or ports[name]['direction'] != 'output':
            raise ValueError(f'{name}: expectation requires an output')
        if type(value) is not int or not 0 <= value < 1 << ports[name]['width']:
            raise ValueError(f'{name}: expected value must fit the output width')
    declarations = []
    for name, port in ports.items():
        if port['direction'] == 'output':
            declarations.append(f"wire [{port['width'] - 1}:0] pin_{name};")
    declarations.append(f"assign pin_{uart['tx']} = uart_tx;")
    declarations.append(f"localparam logic [31:0] BOOT_UART_BASE = 32'h{service['uart_base']:08x};")
    gpio = dict(role_pins(roles(layout))).get('gpio_out', 'gpio_out')
    gpio_value = f'pin_{gpio}' if ports.get(gpio, {}).get('direction') == 'output' else "8'b0"
    declarations.append(f'assign application_gpio_out = {gpio_value};')
    outputs = [f'pin_{name}' for name, port in ports.items() if port['direction'] == 'output']
    declarations.append('assign application_outputs = ' +
                        ('{' + ', '.join(reversed(outputs)) + '}' if outputs else "1'b0") + ';')
    connections = ['.clk(clk)', '.n_rst(n_rst)', '.peripheral_clk(peripheral_clk)',
                   '.peripheral_n_rst(n_rst)', '.test_port(debug_bus)', '.halted(halted)', '.mmio(external_bus)',
                   ".dbg_addr('0)", ".dbg_write(1'b0)", ".dbg_data_in('0)", '.dbg_data_out()',
                   '.RESTART_APPLICATION(restart_application)',
                   ".soft_irq(1'b0)", ".timer_irq(1'b0)", ".external_irq(1'b0)"]
    connections.extend(f'.{name}({name})' for name in layout.memory_ports)
    for name, port in ports.items():
        if name == uart['tx']:
            value = 'uart_tx'
        elif name == uart['rx']:
            value = 'uart_rx'
        elif name in loopbacks:
            value = ' & '.join(f'pin_{source}' for source in loopbacks[name])
        elif port['direction'] == 'input':
            value = f"{port['width']}'d{port.get('idle', 0)}"
        elif port['direction'] == 'output':
            value = f'pin_{name}'
        else:
            raise ValueError(f'{name}: application simulation supports input/output peripheral ports')
        connections.append(f'.{name}({value})')
    top = layout.components.entry(layout.assembly_path, 'soc')['top']
    (Path(output) / 'app_soc_instance.vh').write_text(
        '// Generated from the selected SoC entry point and peripheral ports.\n' +
        '\n'.join(declarations) + '\n' +
        f'{top} #(.ENABLE_APP_RESTART(1), .ASYNC_PERIPHERALS(ASYNC_PERIPHERALS),\n'
        '    .MEM_INIT_FILE(RAM_IMAGE), .BOOT_ROM_INIT_FILE(ROM_IMAGE)) dut (\n'
        '    ' + ',\n    '.join(connections) + '\n);\n')
    return output_parameters(ports, pin_expectations)


def execute(command, output, log, *, live=False, record=None, timeout=180):
    """Run with bounded logs, output budget and a host deadline.

    live also streams the output to stdout. A nonzero exit raises RuntimeError.
    """
    command = list(map(str, command))
    if record is not None:
        record['commands'].append({'argv': command, 'cwd': str(output)})
    print('Running:', ' '.join(command), flush=True)
    try:
        # Application UART is data; the bench's completion marker and exit
        # status determine success.
        return run_command(command, log, cwd=output, timeout=timeout, live=live,
                           check_output=False)
    except (RuntimeError, subprocess.TimeoutExpired):
        if not live and log.exists():
            print(log.read_text(errors='replace')[-8000:], file=sys.stderr)
        raise


def simulate(layout, app, output, *, expect=None, timeout_ms=100, record=None,
             loopbacks=None, pin_expectations=None, rx_trigger=None, rx_byte=0,
             profile=False, profile_trace=None, cache_opt=False):
    """Simulate app on layout's SoC; return the simulation.json record."""
    performance.validate_options(profile, profile_trace, cache_opt)
    if type(timeout_ms) is not int or not 0 < timeout_ms < 2**31:
        raise ValueError('Application simulation timeout-ms must be positive and below 2^31')
    if expect == '':
        raise ValueError('EXPECT must contain text, or omit it to finish on masked WFI')
    if rx_trigger is not None and (not isinstance(rx_trigger, str) or not rx_trigger):
        raise ValueError('RX trigger must contain text')
    if type(rx_byte) is not int or not 0 <= rx_byte <= 255:
        raise ValueError('RX byte must fit one byte')
    with session() as budget:
        output = Path(output).resolve()
        model = budget.bind(output / 'model', generated=True)
        (output / 'simulation.json').unlink(missing_ok=True)
        profile_output = output / 'profile'
        performance.reset(profile_output)
        if profile:
            performance.require_probe(layout)
            profile_elf = Path(app).resolve()
            elf_hash = performance.sha256(profile_elf)
        ram = prepare(layout, app, output, loopbacks=loopbacks, pin_expectations=pin_expectations)
        loader = build('loader', output / 'loader', clock_hz=round(layout.target_clock_mhz * 1_000_000),
                       peripheral_hz=layout.peripheral_hz, selected_layout=layout)
        if profile:
            config = performance.configuration(layout, clock_hz=loader['clock_hz'],
                                               peripheral_hz=loader['peripheral_hz'],
                                               ram_read_cycles=None if layout.external_memory else 1)
            workload = {'name': profile_elf.stem, 'elf': str(profile_elf),
                        'binary_sha256': elf_hash, 'baud': loader['baud'],
                        'loopbacks': loopbacks or {}, 'pin_expectations': pin_expectations or {},
                        'rx_trigger': rx_trigger, 'rx_byte': rx_byte}
        probe_flags, probe_inputs = cache_analysis.probe(layout, output, cache_opt)
        command = [os.environ.get('VERILATOR', 'verilator'), '--binary', '--timing', '--assert',
                   *MODEL_WARNINGS, '-Wno-WIDTH', '--build-jobs', str(verilator_jobs()), *compiler_flags(),
                   *layout.verilator_flags(), *probe_flags,
                   '-I' + str(output),
                   '-I' + str(ROOT / 'verification'), '-I' + str(ROOT / 'testbench/soc'),
                   '+define+PRISM_SYSTEM_APP', '--top-module', 'system_tb', '-GCASE="application"',
                   '-GASYNC_PERIPHERALS=1', f'-GRAM_IMAGE="{ram}"', f'-GPERFORMANCE_PROFILE={int(profile)}',
                   f'-GROM_IMAGE="{output / "loader/boot_rom.mem"}"',
                   f'-GCLOCK_HZ={loader["clock_hz"]}', f'-GPERIPHERAL_HZ={loader["peripheral_hz"]}',
                   f'-GBAUD={loader["baud"]}', '--Mdir', model, '-o', 'simulate',
                   *layout.synthesis_sources(wrapper=False), ROOT / 'testbench/soc/system_tb.sv']
        command += [f'-G{key}={value}' for key, value in
                    output_parameters(layout.assembly['peripheral_ports'], pin_expectations or {}).items()]
        if rx_trigger is not None:
            command += [f'-GRX_TRIGGER={json.dumps(rx_trigger)}', f'-GRX_BYTE={rx_byte}']
        if record is not None:
            record['commands'].append({'argv': list(map(str, command)), 'cwd': str(ROOT)})
        compile_model(command, output / 'compile.log', inputs=probe_inputs)
        command = [model / 'simulate', f'+TIMEOUT_MS={timeout_ms}']
        command += [f'+EXPECT={expect}'] if expect is not None else ['+FINISH_ON_WFI']
        if profile:
            command += performance.capture_args(profile_output, profile_trace, cache_opt=cache_opt)
        execute(command, output, output / 'simulate.log', live=True, record=record, timeout=300)
        if 'PASS: application' not in (output / 'simulate.log').read_text(errors='replace'):
            raise RuntimeError(f'Simulator exited without application completion; see {output / "simulate.log"}')
        result = {'app': str(Path(app).resolve()), 'ram_image': str(ram),
                  'loader': str(output / 'loader/build.json'), 'transcript': str(output / 'simulate.log'),
                  'clock_hz': loader['clock_hz'], 'peripheral_hz': loader['peripheral_hz'], 'baud': loader['baud']}
        result.update(loopbacks=loopbacks or {}, pin_expectations=pin_expectations or {},
                      rx_trigger=rx_trigger, rx_byte=rx_byte)
        if profile:
            if layout.digest() != config['rtl_sha256'] or performance.sha256(profile_elf) != workload['binary_sha256']:
                raise RuntimeError('Application or hardware inputs changed during profiling; rerun the simulation')
            end = 'uart_expect_and_pins' if expect is not None else 'masked_wfi_retirement'
            path = performance.publish(profile_output, config=config, workload=workload,
                                       boundary={'mode': 'application', 'start': 'first_installed_ram_retirement',
                                                 'end': end, 'expect': expect},
                                       trace_limit=profile_trace, cache_opt=cache_opt)
            result['performance_profile'] = str(path.relative_to(output))
        (output / 'simulation.json').write_text(json.dumps(result, indent=2) + '\n')
        return result
