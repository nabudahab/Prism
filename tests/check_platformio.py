#!/usr/bin/env python3
"""Build a PlatformIO project and upload through a pseudo-terminal loader model.

Run: python3 tests/check_platformio.py [--pio EXE --core-dir DIR --output DIR]
Copies a cached tool-scons package into an isolated Core directory and keeps
numbered logs under build/platformio-check. Builds and uploads
examples/platformio, then checks a mixed C/C++/assembly project with a local
library, rebuilds after ISA and memory-map changes, and the relocated entry
address. Installs a packaged SoC starter outside the checkout and checks its
bundled target and application header, then a packaged map-only starter and its
incremental register/map generation. A PTY peer models the boot service's byte
protocol and checks uploaded bytes and CRC."""
import argparse
import configparser
import json
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from tests.soc_inputs import fixture_input, fixture_path
from scripts.uart_upload import load_image


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pio', default=os.environ.get('PIO', 'pio'), help='working PlatformIO Core 6 executable')
    parser.add_argument('--output', type=Path, default=ROOT / 'build/platformio-check')
    parser.add_argument('--core-dir', type=Path, help='isolated Core directory; default OUTPUT/core')
    parser.add_argument('--scons', type=Path, default=Path.home() / '.platformio/packages/tool-scons',
                        help='cached PIO tool-scons package to copy into the isolated core')
    args = parser.parse_args()
    output = args.output.resolve()
    core = args.core_dir.resolve() if args.core_dir else output / 'core'
    cached = core / 'packages/tool-scons'
    if not cached.exists():
        if not args.scons.is_dir():
            parser.error('An existing tool-scons cache is required; select it with --scons')
        cached.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(args.scons, cached)
    output.mkdir(parents=True, exist_ok=True)
    environ = {**os.environ, 'PLATFORMIO_CORE_DIR': str(core),
               'PLATFORMIO_SETTING_ENABLE_TELEMETRY': 'no',
               'PLATFORMIO_SETTING_CHECK_PLATFORMIO_INTERVAL': '999999999'}
    counter = 0  # log number tracks each build and upload in order

    def run(project, *options, success=True):
        nonlocal counter
        counter += 1
        command = [args.pio, 'run', '--project-dir', str(project), *options]
        process = subprocess.Popen(command, env=environ, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, text=True, start_new_session=True)
        try:
            text, _ = process.communicate(timeout=60)  # wall-clock seconds for one PIO command
        except BaseException:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            raise
        log = output / f'{counter:02d}.log'
        log.write_text(text)
        if (process.returncode == 0) != success:
            raise RuntimeError(f'Unexpected PlatformIO exit {process.returncode}; inspect {log}\n{text}')
        return text

    # The maintained example checks that a second build reuses its objects.
    template = ROOT / 'examples/platformio'
    example = output / 'example'
    (example / 'src').mkdir(parents=True, exist_ok=True)
    shutil.copyfile(template / 'src/main.c', example / 'src/main.c')
    settings = configparser.ConfigParser(interpolation=None)
    settings.read(template / 'platformio.ini')
    for section in settings.sections():
        options = settings[section]
        options['platform'] = 'symlink://' + str((template / options['platform'].removeprefix('symlink://')).resolve())
        options['custom_memory_map'] = str((template / options['custom_memory_map']).resolve())
    with (example / 'platformio.ini').open('w') as file:
        settings.write(file)
    run(example)
    assert 'Compiling' not in run(example), 'Unchanged example rebuilt unexpectedly'

    def upload(project, expected):
        # Give the uploader the slave pathname. The loader model owns the master.
        master, slave = pty.openpty()
        errors = []
        uploaded = []
        try:
            def read_exact(size):
                result = bytearray()
                deadline = time.monotonic() + 30
                while len(result) < size:
                    if not select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
                        raise TimeoutError('UART emulator timed out')
                    result.extend(os.read(master, size - len(result)))
                return bytes(result)

            # Loader side of docs/uart_upload.md: PRSM -> PBL3, little-endian
            # length and CRC-32 -> H, image bytes -> K.
            def loader():
                try:
                    assert read_exact(4) == b'PRSM'
                    os.write(master, b'PBL3')
                    length, crc = struct.unpack('<II', read_exact(8))
                    os.write(master, b'H')
                    image = read_exact(length)
                    assert image == expected and zlib.crc32(image) == crc
                    uploaded.append(image)
                    os.write(master, b'K')
                except BaseException as error:
                    errors.append(error)

            worker = threading.Thread(target=loader, daemon=True)
            worker.start()
            result = run(project, '-t', 'upload', '--upload-port', os.ttyname(slave))
            worker.join(5)
            assert not worker.is_alive() and not errors, f'UART emulator failed: {errors}'
            assert uploaded and 'Uploaded and CRC-verified' in result
        finally:
            os.close(master)
            os.close(slave)

    generated = example / '.pio/build/prism/generated'
    target = json.loads((generated / 'software-target.json').read_text())
    ram = target['memory_map']['storage']['ram']
    capacity = ram['bytes'] - target['hart_count'] * target['runtime']['stack_bytes']
    upload(example, load_image(generated.parent / 'firmware.elf', ram['base'], capacity))
    example_ini = example / 'platformio.ini'
    original = example_ini.read_text()
    example_ini.write_text(original + f'custom_soc = {fixture_path("coherent_pair")}\ncustom_hart_count = 2\n')
    rejected = run(example, success=False)
    assert 'SoC manifest supplies the ISA, ABI, map, hart count and runtime' in rejected
    example_ini.write_text(original)

    # Exercise source discovery and a local library in an independent mixed-language project.
    project = output / 'multisource'
    source = project / 'src'
    source.mkdir(parents=True, exist_ok=True)
    ini = project / 'platformio.ini'
    config = f'''[env:test]
platform = symlink://{ROOT}/firmware/platformio
custom_memory_map = {fixture_input("scalar", "memory")}
custom_march = rv32i_zicsr_zifencei
custom_abi = ilp32
'''
    ini.write_text(config)
    (source / 'main.c').write_text('#include "arithmetic.h"\nextern int twice(int); '
        'extern int assembly_value(void); int main(void) { volatile int result = '
        'twice(add(assembly_value(),3)); for (;;) {} return result; }\n')
    (source / 'add.c').unlink(missing_ok=True)
    library = project / 'lib/arithmetic'
    (library / 'include').mkdir(parents=True, exist_ok=True)
    (library / 'src').mkdir(exist_ok=True)
    (library / 'include/arithmetic.h').write_text('int add(int a, int b);\n')
    (library / 'src/add.c').write_text('int add(int a,int b) { return a+b; }\n')
    (source / 'twice.cpp').write_text('extern "C" int twice(int value) { return value*2; }\n')
    (source / 'assembly.S').write_text('.text\n.global assembly_value\nassembly_value:\nli a0,7\nret\n')
    run(project)
    stable = run(project)
    assert 'Compiling' not in stable and 'Linking' not in stable

    # Change one build input at a time to distinguish recompiling from relinking.
    config = config.replace('rv32i_zicsr_zifencei', 'rv32i_zicsr')
    ini.write_text(config)
    assert 'Compiling' in run(project), 'ISA change did not rebuild sources'
    memory = project / 'memory.toml'
    from scripts.build.registers import copy_map
    copy_map(fixture_input('scalar', 'memory'), memory)
    memory.write_text(memory.read_text().replace(
        'ram_base = 0x80000000', 'ram_base = 0x90000000'))
    ini.write_text(config.replace(str(fixture_input('scalar', 'memory')), str(memory)))
    assert 'Linking' in run(project), 'Memory-map change did not relink'
    elf = (project / '.pio/build/test/firmware.elf').read_bytes()
    # ELF e_entry (offset 24) is SDK startup, which follows the 36-byte application
    # header inside the relocated 64 KiB RAM at 0x90000000.
    assert 0x90000024 <= struct.unpack_from('<I', elf, 24)[0] < 0x90010000, 'Wrong relocated startup entry'
    def unpack(destination, *options):
        """Package a starter, extract it and return its project directory."""
        package = subprocess.run([sys.executable, ROOT / 'scripts/package_platformio.py',
                                  *options, '--output', output / 'dist'],
                                 check=True, capture_output=True, text=True)
        bundle = Path(package.stdout.splitlines()[-1])
        with zipfile.ZipFile(bundle) as archive:
            archive.extractall(destination)
        return destination / 'prism-firmware-example'

    # Install the released platform and build the starters without checkout paths.
    with tempfile.TemporaryDirectory(prefix='prism package ') as directory:
        external = Path(directory)
        assert not external.is_relative_to(ROOT)
        # The SoC starter builds against its bundled software target.
        project = unpack(external / 'soc', '--soc', fixture_path('coherent_pair'))
        config = (project / 'platformio.ini').read_text()
        assert str(ROOT) not in config and 'custom_prism_root' not in config
        assert 'custom_target = target' in config and 'custom_memory_map' not in config
        run(project)
        firmware = project / '.pio/build/prism/firmware.elf'
        target = json.loads((project / 'target/software-target.json').read_text())
        ram = target['memory_map']['storage']['ram']
        capacity = ram['bytes'] - target['hart_count'] * target['runtime']['stack_bytes']
        image = load_image(firmware, ram['base'], capacity)
        assert image.startswith(b'PRM4'), 'Packaged runtime did not emit the v4 application header'
        assert struct.unpack_from('<I', image, 16)[0] == ram['base'] + capacity
        upload(project, image)
        stable = run(project)
        assert 'Compiling' not in stable and 'Linking' not in stable, 'Unchanged SoC starter rebuilt'

        # The map-only starter regenerates its headers from its editable map.
        project = unpack(external / 'map')
        app = project / 'src/main.c'
        memory = project / 'memory.toml'
        ini = project / 'platformio.ini'
        config = ini.read_text()
        assert str(ROOT) not in config and 'custom_prism_root' not in config
        run(project)
        database = project / 'compile_commands.json'
        records = json.loads(database.read_text())
        assert any(Path(record['file']) == app for record in records), 'Application missing from editor database'
        clangd = project / '.clangd'
        assert '--target=riscv32-unknown-elf' in clangd.read_text(), 'Missing standalone RV32 editor target'
        owned_config = clangd.read_text() + '\n# Application-owned editor settings.\n'
        clangd.write_text(owned_config)
        generated = project / '.pio/build/prism/generated'
        firmware = project / '.pio/build/prism/firmware.elf'
        assert (generated / 'prism_irq_handlers.h').is_file(), 'Missing generated IRQ declarations'
        assert (generated.parent / 'runtime/prism_irq_dispatch.c.o').is_file(), 'Missing IRQ dispatcher object'
        target = json.loads((generated / 'software-target.json').read_text())
        ram = target['memory_map']['storage']['ram']
        capacity = ram['bytes'] - target['hart_count'] * target['runtime']['stack_bytes']
        upload(project, load_image(firmware, ram['base'], capacity))
        header = generated / 'prism_memory_map.h'
        stamp = header.stat().st_mtime_ns
        stable = run(project)
        assert 'Compiling' not in stable and 'Linking' not in stable, 'Unchanged application rebuilt'
        assert header.stat().st_mtime_ns == stamp, 'Unchanged map rewrote the header'
        assert clangd.read_text() == owned_config, 'Build overwrote application-owned editor configuration'

        # Add a software-only reservation, then change its register layout and address.
        schema = project / 'registers/fixture.toml'
        schema.write_text('''name = "fixture"
[interfaces]
software = "example_fixture_v1"
[[registers]]
name = "control"
offset = 0
access = "rw"
[registers.fields]
enable = { lsb = 0, width = 1 }
''')
        original_map = memory.read_text()
        fixture = '\nfixture = { base = 0x40200000, bytes = 0x1000, registers = "registers/fixture.toml" }\n'
        assert '0x40200000' not in original_map and '0x40201000' not in original_map
        memory.write_text(original_map + fixture)
        app.write_text('#include <stdint.h>\n#include "prism_memory_map.h"\n'
                       '_Static_assert(PRISM_FIXTURE_BASE == 0x40200000, "fixture base");\n'
                       '_Static_assert(PRISM_FIXTURE_BYTES == 0x1000, "fixture extent");\n'
                       'int main(void) { for (;;) { PRISM_FIXTURE->control = '
                       'PRISM_FIXTURE_CONTROL_ENABLE_MASK; } }\n')
        assert 'Compiling' in run(project), 'Fixture reservation did not rebuild the application'
        assert '#define PRISM_FIXTURE_BASE 0x40200000' in header.read_text()
        assert '#define PRISM_FIXTURE_BYTES 0x00001000' in header.read_text()
        assert schema.read_text().count('lsb = 0') == 1
        schema.write_text(schema.read_text().replace('lsb = 0', 'lsb = 2'))
        assert 'Compiling' in run(project), 'Register-layout edit did not rebuild the application'
        assert 'PRISM_FIXTURE_CONTROL_ENABLE_MASK 0x00000004' in header.read_text()
        assert app.read_text().count('0x40200000') == 1
        memory.write_text(original_map + fixture.replace('0x40200000', '0x40201000'))
        app.write_text(app.read_text().replace('0x40200000', '0x40201000'))
        assert 'Compiling' in run(project), 'Changed fixture address did not rebuild the application'
        assert '#define PRISM_FIXTURE_BASE 0x40201000' in header.read_text()
        # The overlap trial places the fixture at a base reserved by the map.
        memory.write_text(original_map + fixture.replace('0x40200000', '0x40020000'))
        rejected = run(project, success=False)
        assert 'overlap' in rejected.lower(), 'Overlapping map did not produce an actionable error'
        assert 'Compiling' not in rejected, 'Compiler ran before invalid map rejection'
        memory.write_text(original_map + fixture.replace('0x40200000', '0x40201000'))
        run(project)
        upload(project, load_image(firmware, ram['base'], capacity))
        for source, name in ((ini, 'platformio.ini'), (header, 'prism_memory_map.h'),
                             (firmware, 'firmware.elf'), (database, 'compile_commands.json'),
                             (clangd, 'clangd.yaml')):
            shutil.copyfile(source, output / ('tested-' + name))
    print(f'PASS: PIO example, mixed-language build, packaged SoC and map-only starters, incremental ISA/map/register checks '
          f'and UART upload via PTY; logs: {output}')


if __name__ == '__main__':
    main()
