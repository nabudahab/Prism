"""Build an immutable UART loader or an uploadable RAM application.

Library for system_boot, sim_app and verification runners. build() takes the
SoC Layout, its boot service and runtime; a loader build needs the CPU and
peripheral clocks it will run at. Rejects incompatible contracts,
clock/baud/timeout values and images that overlap the protected stack."""
import json
import hashlib
import os
from pathlib import Path
import subprocess
import sys
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build import isa
from scripts.build.layout import Layout
from scripts.build.software import boot_service, runtime_profile, validate_compiler
from scripts.compile_commands import entries, publish, write_database
from scripts.uart_upload import BOOT_SERVICE_BAUD as LOADER_BAUD

# The boot service's receive timeout.
LOADER_TIMEOUT_MS = 1000


def compiler_diagnostic(gcc, diagnostic, log):
    """Explain a compiler crash or missing frontend while preserving ordinary build errors."""
    diagnostic = diagnostic.lower()
    if 'internal compiler error' in diagnostic:
        problem = 'compiler failed internally'
    elif 'cc1' in diagnostic and ('cannot execute' in diagnostic or 'no such file' in diagnostic):
        problem = 'compiler frontend cc1 is unavailable'
    else:
        return None
    return (f'{gcc}: {problem}. Select a working toolchain with CROSS_COMPILE; '
            'see docs/getting-started.md for the xPack GCC setup and '
            f'{log} for the compiler diagnostic')


def loader_defines(clock_hz, peripheral_hz, baud=LOADER_BAUD, timeout_ms=LOADER_TIMEOUT_MS):
    """Return the loader's -D timing flags.

    RX_TIMEOUT_CYCLES counts CPU cycles (clock_hz * timeout_ms / 1000) and must
    fit in 1..2**31-1. The UART needs at least eight peripheral clocks per bit.
    """
    if clock_hz <= 0 or baud <= 0 or peripheral_hz // baud < 8 or not 0 < clock_hz * timeout_ms // 1000 < 2**31:
        raise ValueError('Invalid clock/baud/timeout; UART requires at least eight clocks per bit')
    return [f'-DCLOCK_HZ={clock_hz}u', f'-DUART_CLOCK_HZ={peripheral_hz}u',
            f'-DBAUD={baud}u', f'-DRX_TIMEOUT_CYCLES={clock_hz * timeout_ms // 1000}u']


def word_image(data, capacity, fill_word):
    if not 0 < len(data) <= capacity:
        raise ValueError(f'ROM image must contain 1..{capacity} bytes')
    data += b'\0' * (-len(data) % 4)
    words = [int.from_bytes(data[i:i + 4], 'little') for i in range(0, len(data), 4)]
    words.extend([fill_word] * (capacity // 4 - len(words)))
    return ''.join(f'{word:08x}\n' for word in words)


def build(kind, output, source=None, *, clock_hz=None, peripheral_hz=None, baud=LOADER_BAUD,
          timeout_ms=LOADER_TIMEOUT_MS, defines=(), config=None, runtime=None, service=None,
          selected_layout=None):
    """Build a loader (boot service) or app (RAM application from source) into output.

    A loader needs clock_hz and peripheral_hz: the CPU and peripheral clocks of
    the hardware or bench that runs it.

    Deletes the previous program.elf/.bin, build.json, boot_rom.mem and
    uart_loader_image.vh first, so a failed build leaves no stale upload image.
    Writes program.elf, program.bin, build.log, compile_commands.json and
    build.json; a loader also writes boot_rom.mem and uart_loader_image.vh. An
    app must fit in RAM below the loader's stack reservation. Returns the
    build.json metadata.
    """
    if selected_layout is None and config is None:
        raise ValueError('Firmware build requires a SoC manifest or resolved layout')
    layout = selected_layout if selected_layout is not None else Layout(config)
    service = boot_service(layout, service)
    profile = runtime_profile(layout, runtime or service['runtime'])
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    layout._write_generated(output / 'runtime.ld', f"STACK_SIZE = {profile['stack_bytes']};\n")
    gcc = (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')
    objcopy = (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'objcopy')
    elf, binary = output / 'program.elf', output / 'program.bin'
    # A failed rebuild must not leave a previous successful upload image behind.
    for name in ('program.elf', 'program.bin', 'build.json', 'boot_rom.mem', 'uart_loader_image.vh'):
        (output / name).unlink(missing_ok=True)
    compiler = layout.software_target['compiler']
    if kind == 'loader' and (clock_hz is None or peripheral_hz is None):
        raise ValueError('A loader build needs the CPU and peripheral clocks it runs at')
    if kind == 'loader':
        required = set(service['required_native_extensions'])
        required.add(isa.parse(compiler['march'])[0])
        required.update(isa.ABI_REQUIRED_EXTENSIONS[compiler['abi']])
        compiler = validate_compiler(layout.core['capabilities'], isa.format_march(required), compiler['abi'])
    flags = ['-march=' + compiler['march'], '-mabi=' + compiler['abi'], '-Os', '-ffreestanding', '-fno-builtin',
             '-fno-pic', '-fno-stack-protector', '-msmall-data-limit=0', '-mno-relax',
             '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-nostdlib', '-nostartfiles',
             '-Wl,--no-relax', '-L', str(output), '-L', str(layout.generated)]
    if kind == 'loader':
        inputs = [Path(service['startup']), Path(service['source']), *map(Path, service['sources'])]
        linker = Path(service['linker'])
        flags += ['-Wl,--defsym=BOOT_IMAGE=1', *loader_defines(clock_hz, peripheral_hz, baud, timeout_ms)]
        uart = service['uart']
        if uart['base_symbol'] != f"PRISM_{uart['region'].upper()}_BASE":
            flags.append(f"-DPRISM_BOOT_UART_BASE=0x{service['uart_base']:08x}")
        # The boot service's memory-map header names regions, so pass the controller's own bank address.
        flags += [f"-DPRISM_BOOT_IRQ_BASE=0x{device['base']:08x}" for device in layout.peripherals
                  if 'interrupt_controller' in device['data']]
    else:
        if source is None or not Path(source).is_file():
            raise ValueError('Application C source is required')
        from scripts.software_target import export
        exported = export(layout.memory_path, compiler['march'], output / 'runtime',
                          abi=compiler['abi'], runtime=profile['profile'], selected_layout=layout)
        flags += ['-I', str(output / 'runtime')]
        inputs = [Path(source).resolve(),
                  *map(Path, exported['runtime']['sources'])]
        linker = Path(profile['linker'])
    flags += ['-I', str(layout.generated), *(f'-D{d}' for d in defines)]
    for directory in sorted({str(Path(header).parent) for header in service['headers']}):
        flags += ['-I', directory]
    records = entries([str(path) for path in inputs if path.suffix in ('.c', '.cpp')],
                      [gcc, *flags])
    write_database(output / 'compile_commands.json', records)
    if output.is_relative_to(ROOT) and layout.generated.is_relative_to(ROOT):
        publish(records)
    # -nostdlib omits the memcpy and memset that GCC calls for large copies and its
    # arithmetic helpers too; the ISA/ABI flags select each library's multilib.
    source_arguments = []
    for path in inputs:
        if path.suffix == '.asm':
            source_arguments += ['-x', 'assembler-with-cpp', str(path), '-x', 'none']
        else:
            source_arguments.append(str(path))
    command = [gcc, *flags, '-T', str(linker), *source_arguments, '-lc', '-lgcc', '-o', str(elf)]
    with (output / 'build.log').open('w') as log:
        try:
            subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=True)
        except subprocess.CalledProcessError as error:
            log.flush()
            diagnostic = (output / 'build.log').read_text()
            if kind == 'loader' and 'Image exceeds available memory' in diagnostic:
                raise ValueError(f"{layout.memory_path}: rom_bytes={layout.memory['rom_bytes']}: "
                                 'boot service must fit within the installed ROM; '
                                 f'see {output / "build.log"}') from error
            message = compiler_diagnostic(gcc, diagnostic, output / 'build.log')
            if message:
                raise ValueError(message) from error
            raise
        subprocess.run([objcopy, '-O', 'binary', '--gap-fill=0', str(elf), str(binary)], stdout=log, stderr=subprocess.STDOUT, check=True)
    data = binary.read_bytes()
    if kind == 'loader':
        if not 0 < len(data) <= layout.memory['rom_bytes']:
            raise ValueError(f"{layout.memory_path}: rom_bytes={layout.memory['rom_bytes']}: "
                             f'boot service image ({len(data)} bytes) must be nonempty and fit within ROM')
        # Unused ROM words hold 0x13, nop (addi x0, x0, 0).
        (output / 'boot_rom.mem').write_text(word_image(data, layout.memory['rom_bytes'], 0x13))
        (output / 'uart_loader_image.vh').write_text(f'`define PRISM_UART_LOADER_IMAGE "{output / "boot_rom.mem"}"\n')
    else:
        limit = layout.memory['ram_bytes'] - profile['stack_bytes'] * layout.software_target['hart_count']
        if not 0 < len(data) <= limit:
            raise ValueError('Application image overlaps loader stack')
    metadata = {'kind': kind, 'bytes': len(data), 'elf': str(elf), 'binary': str(binary),
                'ram_base': layout.memory['ram_base'], 'ram_bytes': layout.memory['ram_bytes'],
                'stack_bytes': profile['stack_bytes'], 'hart_count': layout.software_target['hart_count'],
                'application_abi': profile['application_abi'], 'command': command,
                'soc': layout.name, 'boot_service': service['name'], 'runtime': profile['profile'], 'transport': service['transport'],
                'runtime_sha256': hashlib.sha256(Path(profile['profile']).read_bytes()).hexdigest(),
                'service_sha256': hashlib.sha256(Path(service['manifest']).read_bytes()).hexdigest(),
                'compiler': compiler,
                'service_sources': {key: hashlib.sha256(Path(service[key]).read_bytes()).hexdigest()
                                   for key in ('startup', 'source', 'linker')},
                'service_objects': {path: hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in service['sources']},
                'service_headers': {header: hashlib.sha256(Path(header).read_bytes()).hexdigest()
                                   for header in service['headers']},
                'rom_base': layout.memory['rom_base'], 'rom_bytes': layout.memory['rom_bytes']}
    if kind == 'loader':
        metadata.update(clock_hz=clock_hz, peripheral_hz=peripheral_hz, baud=baud, timeout_ms=timeout_ms,
        image_sha256=hashlib.sha256((output / 'boot_rom.mem').read_bytes()).hexdigest())
    (output / 'build.json').write_text(json.dumps(metadata, indent=2) + '\n')
    print(f'{kind}: {len(data)} bytes -> {elf}', flush=True)
    return metadata
