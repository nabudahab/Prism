"""Create an independent firmware application from a validated SoC or system manifest.

Run: make sdk SOC_OR_SYSTEM.toml OUTPUT_DIR=DIR (workflow.py calls create()).
The core's elaborated ISA and installed peripheral bindings supply the software
contract; a system also supplies the clock rates in prism_clocks.h. PlatformIO prepares its compiler and compilation database without
compiling the application. Re-export preserves application sources and rejects
edits to managed SDK files before changing the destination.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from scripts.build.layout import Layout
from scripts.build.software import boot_service, runtime_profile
from scripts.package_platformio import stage_platform
from scripts.software_target import check_header_macros, export
from scripts.uart_upload import BOOT_SERVICE_BAUD


def starter_gpio(layout):
    """Return the installed device that starter() blinks: the first GPIO bank, or None."""
    return next((device for device in layout.peripherals
                 if device['data']['interfaces'].get('software') == 'prism_gpio_registers_v1'), None)


def starter(layout):
    """Blink bit 0 of starter_gpio(layout) under its SoC name; idle without one.

    make sdk and the packaged --soc starter both write this program.
    """
    gpio = starter_gpio(layout)
    includes = '#include <stdint.h>\n#include "prism_memory_map.h"\n#include "riscv.h"\n#include "trap.h"\n\n'
    if gpio is None:
        return includes + 'int main(void)\n{\n    for (;;) {\n        nop();\n    }\n}\n'
    pointer = 'PRISM_' + gpio['name'].upper()
    return includes + f'''int main(void)
{{
    {pointer}->output = 0;
    {pointer}->output_enable = 1u;
    for (;;) {{
        {pointer}->toggle = 1u;
        // Adjust the delay for the CPU clock and desired blink interval.
        for (volatile uint32_t delay = 0; delay < 1000000u; ++delay) {{
        }}
    }}
}}
'''


def system_clocks(system, board, instance, layout):
    """Return the Hz of each hart and each installed device of one SoC instance."""
    from scripts.build.system import device_clock_domains, tile_clock_domains
    from scripts.build.system_platform import device_clock_requirements, domain_rates
    soc = next(soc for soc in system.socs if soc.name == instance)
    devices = device_clock_domains(instance, soc, layout)
    rates = domain_rates(system, board, device_clock_requirements(instance, layout.peripherals, devices))
    return {'harts': [rates[domain] for domain in tile_clock_domains(instance, soc, layout)],
            'devices': {device['name']: rates[domain]
                        for device, domain in zip(layout.peripherals, devices, strict=True)}}


def clocks_header(clocks, memory_header=''):
    """Render prism_clocks.h from system_clocks()."""
    lines = ['/* Generated clock rates in Hz; regenerate them with the system. */',
             '#ifndef PRISM_CLOCKS_H', '#define PRISM_CLOCKS_H', '']
    lines += [f'#define PRISM_HART{hart}_CLOCK_HZ {hz}u' for hart, hz in enumerate(clocks['harts'])]
    lines += ['', '/* The clock that each device counts. */']
    lines += [f'#define PRISM_{name.upper()}_CLOCK_HZ {hz}u' for name, hz in clocks['devices'].items()]
    header = '\n'.join([*lines, '', '#endif']) + '\n'
    check_header_macros(header, memory_header)
    return header


def export_target(layout, target_dir, clocks=None):
    """Write the SoC's software target with checkout-independent paths.

    The installed peripherals supply the device bindings and interrupt names,
    so a renamed device keeps its SoC name. make sdk and the packaged --soc
    starter both build against this directory. clocks is system_clocks() of the
    SoC's system; without it the target has no prism_clocks.h.
    """
    service = boot_service(layout)
    profile = runtime_profile(layout, service['runtime'])
    compiler = layout.software_target['compiler']
    target = export(layout.memory_path, compiler['march'], target_dir,
                    abi=compiler['abi'], runtime=profile['profile'], selected_layout=layout)
    target.update(soc=layout.name, core=layout.core['name'],
                  cores=[hart['core'] for hart in target['harts']],
                  native_isa=layout.core['capabilities']['native_march'],
                  peripherals=layout.software_target['peripherals'])
    target['runtime']['sources'] = [Path(source).name for source in target['runtime']['sources']]
    target['artifacts'] = {key: Path(value).name for key, value in target['artifacts'].items()}
    if clocks is not None:
        memory_header = (target_dir / target['artifacts']['header']).read_text()
        (target_dir / 'prism_clocks.h').write_text(clocks_header(clocks, memory_header))
        target['clocks'] = clocks
        target['artifacts']['clocks_header'] = 'prism_clocks.h'
    inputs = {}
    for index, (source, digest) in enumerate(target['inputs'].items()):
        path = Path(source)
        label = ('repository/' + path.relative_to(ROOT).as_posix()
                 if path.is_relative_to(ROOT) else f'external/{index}/{path.name}')
        inputs[label] = digest
    target['inputs'] = inputs
    target['limitations'] = ['The programmed boot service must use the same RAM map and runtime ABI.']
    (target_dir / 'software-target.json').write_text(json.dumps(target, indent=2) + '\n')
    return target


def stage_project(layout, directory, clocks=None):
    """Write a portable SDK snapshot; application sources stay outside sdk/."""
    export_target(layout, directory / 'sdk/target', clocks)
    compiler = layout.software_target['compiler']
    stage_platform(directory / 'sdk/platform')
    (directory / 'main.c').write_text(starter(layout))
    (directory / 'platformio.ini').write_text('''[platformio]
src_dir = .
platforms_dir = .pio/platforms

[env:prism]
platform = file://sdk/platform
custom_target = sdk/target
build_src_filter = +<*> -<sdk/> -<.pio/> -<build/> -<lib/> -<test/> -<.git/>
upload_protocol = custom
upload_speed = BAUD
monitor_speed = BAUD
'''.replace('BAUD', str(BOOT_SERVICE_BAUD)))
    (directory / 'Makefile').write_text('''.DEFAULT_GOAL := all
PIO ?= pio
.PHONY: all upload monitor clean

all:
	$(PIO) run

upload:
	$(if $(PORT),,$(error Set PORT to the boot service UART device))
	$(PIO) run -t upload --upload-port "$(PORT)"

monitor:
	$(if $(PORT),,$(error Set PORT to the boot service UART device))
	$(PIO) device monitor --port "$(PORT)" --baud BAUD

clean:
	$(PIO) run -t clean
'''.replace('BAUD', str(BOOT_SERVICE_BAUD)))
    (directory / '.clangd').write_text((ROOT / 'firmware/platformio/clangd.yaml').read_text())
    vscode = directory / '.vscode'
    vscode.mkdir()
    (vscode / 'c_cpp_properties.json').write_text(json.dumps({'configurations': [{
        'name': 'Prism', 'compileCommands': '${workspaceFolder}/compile_commands.json',
        'includePath': ['${workspaceFolder}/sdk/target'],
        'compilerArgs': [f"-march={compiler['march']}", f"-mabi={compiler['abi']}"],
        'cStandard': 'gnu11', 'cppStandard': 'gnu++17',
    }], 'version': 4}, indent=2) + '\n')
    (directory / '.gitignore').write_text('.pio/\nbuild/\ncompile_commands.json\nsdk/setup.log\n')
    (directory / 'README.md').write_text(
        f'# {layout.name} firmware\n\n'
        f'This application targets `{layout.core["name"]}` with `{compiler["march"]}` '
        f'and `{compiler["abi"]}`. Open this directory in Zed or VS Code and edit `main.c`.\n\n'
        'Run `pio run` or `make` to compile. The ELF and binary are '
        '`.pio/build/prism/firmware.elf` and `firmware.bin`. Add application sources '
        'beside `main.c` and libraries under `lib/`.\n\n'
        'Program the matching FPGA design and boot service separately. Connect the UART, '
        'reset into ROM and run `pio run -t upload --upload-port DEVICE` '
        'or `make upload PORT=DEVICE`. Use `make monitor PORT=DEVICE` for serial output.\n\n'
        'The starter toggles bit 0 of the first installed GPIO when one is present; '
        'connect that output to an LED in the board configuration. '
        'The boot service supplies stack setup, BSS clearing and trap dispatch. '
        'Define callbacks from `trap.h` and acknowledge enabled device interrupts.\n\n'
        'The `sdk/` directory contains the hardware contract and build tools. '
        'Regenerate it from the matching SoC or system manifest after hardware changes. '
        'SDK setup preserves `main.c` and other application sources. '
        'Application cleanup preserves the SDK and editor metadata.\n')


def publish(directory, output):
    """Check every managed-file conflict before publishing a refreshed SDK."""
    inventory_path = output / 'sdk/files.json'
    if any(path.is_symlink() for path in (output, inventory_path, *inventory_path.parents)
           if path == output or output in path.parents):
        raise ValueError('SDK output paths must be ordinary directories and files')
    previous = json.loads(inventory_path.read_text()) if inventory_path.is_file() else {}
    if not isinstance(previous, dict) or any(
            Path(name).is_absolute() or '..' in Path(name).parts for name in previous):
        raise ValueError('Invalid SDK file inventory')
    files = {path.relative_to(directory).as_posix(): path.read_bytes()
             for path in directory.rglob('*') if path.is_file()}
    conflicts = []
    for name in files.keys() | previous.keys():
        destination = output / name
        if any(path.is_symlink() for path in (destination, *destination.parents)
               if path == output or output in path.parents):
            conflicts.append(name)
    for name, content in files.items():
        destination = output / name
        if name == 'main.c' and destination.is_file():
            continue
        if destination.exists():
            if destination.is_symlink() or not destination.is_file():
                conflicts.append(name)
                continue
            observed = destination.read_bytes()
            if observed != content and hashlib.sha256(observed).hexdigest() != previous.get(name):
                conflicts.append(name)
    for name in previous.keys() - files.keys():
        destination = output / name
        if destination.is_file() and hashlib.sha256(destination.read_bytes()).hexdigest() != previous[name]:
            conflicts.append(name)
    if conflicts:
        raise ValueError('SDK setup preserves edited files; move these files aside before refreshing: ' +
                         ', '.join(sorted(conflicts)))
    for name, content in files.items():
        destination = output / name
        if name == 'main.c' and destination.exists():
            continue
        destination.parent.mkdir(parents=True, exist_ok=True)
        if not destination.exists() or destination.read_bytes() != content:
            destination.write_bytes(content)
    for name in previous.keys() - files.keys():
        if name != 'main.c':
            (output / name).unlink(missing_ok=True)
    inventory_path.write_text(json.dumps({name: hashlib.sha256(content).hexdigest()
                                          for name, content in files.items()}, indent=2) + '\n')


def select_instance(system, instance):
    """Return the SoC that instance names, or the only one."""
    socs = {soc.name: soc for soc in system.socs}
    if instance is None and len(socs) > 1:
        raise ValueError('sdk: set INSTANCE to one of ' + ', '.join(socs))
    if instance is not None and instance not in socs:
        raise ValueError(f'sdk: INSTANCE must be one of {", ".join(socs)}')
    return socs[instance] if instance else next(iter(socs.values()))


def create(config, output, *, system=False, instance=None):
    """Create or refresh OUTPUT from a SoC manifest, or from one SoC instance of a system manifest."""
    config = Path(config).expanduser().resolve()
    output = Path(output).expanduser().absolute()
    if output.is_symlink() or output == ROOT or output in ROOT.parents:
        raise ValueError('OUTPUT_DIR must be an application directory, outside maintained Prism sources')
    output = output.resolve()
    if output == ROOT or output in ROOT.parents:
        raise ValueError('OUTPUT_DIR must be an application directory, outside maintained Prism sources')
    if output.exists() and not output.is_dir():
        raise ValueError('OUTPUT_DIR must name an application directory')
    if output.is_relative_to(ROOT) and output.relative_to(ROOT).parts[0] in (
            'source', 'scripts', 'configs', 'docs', 'verification', 'firmware'):
        raise ValueError('OUTPUT_DIR must be outside maintained Prism sources')
    pio = shutil.which(os.environ.get('PIO', 'pio'))
    if not pio:
        raise ValueError('Install PlatformIO Core before running make sdk')
    setup_log = output / 'sdk/setup.log'
    for path in (setup_log, output / 'compile_commands.json'):
        if path.is_symlink() or (path.exists() and not path.is_file()):
            raise ValueError(f'{path}: SDK setup output requires a regular file')
    platforms = output / '.pio/platforms'
    if platforms.is_symlink() or not platforms.resolve().is_relative_to(output):
        raise ValueError('The application PlatformIO directory must stay inside OUTPUT_DIR')

    if system:
        from scripts.build.system import load_system
        _, specification, board, _ = load_system(config)
        soc = select_instance(specification, instance)
        config = Path(soc.config)
    elif instance is not None:
        raise ValueError('sdk: INSTANCE selects a SoC of a system manifest; this is a SoC manifest')
    with tempfile.TemporaryDirectory(prefix='prism-sdk-') as temporary:
        temporary = Path(temporary)
        layout = Layout(config, build_root=temporary / 'layout')
        clocks = system_clocks(specification, board, soc.name, layout) if system else None
        directory = temporary / 'application'
        directory.mkdir()
        stage_project(layout, directory, clocks)
        publish(directory, output)
    command = [pio, 'run', '--project-dir', str(output), '--target', 'compiledb']
    if platforms.is_dir():
        shutil.rmtree(platforms)
    result = subprocess.run(command, capture_output=True, text=True)
    with tempfile.TemporaryDirectory(prefix='.setup-', dir=setup_log.parent) as temporary:
        log = Path(temporary) / setup_log.name
        log.write_text(result.stdout + result.stderr)
        log.replace(setup_log)
    if result.returncode:
        raise ValueError(f'PlatformIO setup failed; inspect {setup_log}')
    print(f"SDK: {output} ({layout.core['name']}, {layout.software_target['compiler']['march']})")
    print(f'Edit {output / "main.c"}; run pio run --project-dir {output}')
    return output
