#!/usr/bin/env python3
"""Package the PlatformIO SDK and a matching standalone starter project.

Run: python3 scripts/package_platformio.py [--output DIR] [--soc MANIFEST | --memory-map FILE] [--starter-project DIR]
Without --soc the starter builds from an editable map snapshot (the starter's
own map or --memory-map) with its register descriptions, and declares every
mapped region. --soc instead bundles the software target that make sdk exports
for that SoC: its ISA, ABI, hart count, runtime, and the bindings and interrupt
names of its installed devices. Without --starter-project, a --soc starter's
src/main.c is the program make sdk writes for that SoC, so it names only
installed devices, and a map starter's is examples/platformio/src/main.c, which
needs register descriptions for the map's uart and gpio_a regions; pass
--starter-project for a map without them. Validates the inputs and the single-file
starter before staging privately, then publishes <name>-<version>.tar.gz,
prism-firmware-starter-<version>.zip and SHA256SUMS. The ZIP contains the
platform tarball and prism-firmware-example/. Output subdirectories belong to
the caller and are preserved. Archives use fixed timestamps and modes, so
unchanged inputs give identical bytes."""
import argparse
import configparser
import gzip
import hashlib
import io
import json
from pathlib import Path
import shutil
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def archive(directory, destination):
    # Stable metadata permits byte-identical releases from unchanged sources.
    with destination.open('wb') as raw, gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode='w') as tar:
            for path in sorted(directory.rglob('*')):
                if not path.is_file():
                    continue
                data = path.read_bytes()
                info = tarfile.TarInfo(path.relative_to(directory).as_posix())
                info.size = len(data)
                info.mode = 0o644
                tar.addfile(info, io.BytesIO(data))


def stage_platform(package):
    """Write the PlatformIO platform files and release-info.json into PACKAGE.

    The release tarball archives exactly these files, and make sdk writes them
    into an application's sdk/platform/.
    """
    platform = ROOT / 'firmware/platformio'
    metadata = json.loads((platform / 'platform.json').read_text())
    copies = {
        'platform.json': platform / 'platform.json',
        'platform.py': platform / 'platform.py',
        'builder/main.py': platform / 'builder/main.py',
        'clangd.yaml': platform / 'clangd.yaml',
        'README.md': platform / 'README.md',
        'sdk/scripts/__init__.py': ROOT / 'scripts/__init__.py',
        'sdk/scripts/software_target.py': ROOT / 'scripts/software_target.py',
        'sdk/scripts/compile_commands.py': ROOT / 'scripts/compile_commands.py',
        'sdk/scripts/uart_upload.py': ROOT / 'scripts/uart_upload.py',
        'sdk/scripts/uart_bridge.py': ROOT / 'scripts/uart_bridge.py',
        'sdk/scripts/build/__init__.py': ROOT / 'scripts/build/__init__.py',
        'sdk/scripts/build/isa.py': ROOT / 'scripts/build/isa.py',
        'sdk/scripts/build/manifests.py': ROOT / 'scripts/build/manifests.py',
        'sdk/scripts/build/memory.py': ROOT / 'scripts/build/memory.py',
        'sdk/scripts/build/registers.py': ROOT / 'scripts/build/registers.py',
        'sdk/firmware/include/riscv.h': ROOT / 'firmware/include/riscv.h',
        'sdk/firmware/include/unchecked.h': ROOT / 'firmware/include/unchecked.h',
        'sdk/boot/linker.ld': ROOT / 'boot/linker.ld',
        'sdk/boot/image.S': ROOT / 'boot/image.S',
        'sdk/boot/irq.c': ROOT / 'boot/irq.c',
        'sdk/boot/trap.h': ROOT / 'boot/trap.h',
        'sdk/firmware/include/trap_causes.h': ROOT / 'firmware/include/trap_causes.h',
        'sdk/boot/image.h': ROOT / 'boot/image.h',
        'sdk/boot/runtime.toml': ROOT / 'boot/runtime.toml',
        'LICENSE': ROOT / 'LICENSE',
    }
    for relative, source in copies.items():
        destination = package / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, destination)
    inventory = {path.relative_to(package).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
                 for path in sorted(package.rglob('*')) if path.is_file()}
    (package / 'release-info.json').write_text(json.dumps({
        'version': metadata['version'], 'files': inventory,
        'license': metadata['license'],
    }, indent=2) + '\n')


def starter_config(project, platform_name, target=None):
    """Limit the bundled single-file project to self-contained configuration."""
    config = configparser.ConfigParser(interpolation=None)
    try:
        config.read_string((project / 'platformio.ini').read_text())
    except configparser.Error as error:
        raise ValueError(f'{project / "platformio.ini"}: {error}') from error
    if config.defaults():
        raise ValueError('Starter platformio.ini must put options in env sections')
    environment_options = {
        'platform', 'custom_memory_map', 'custom_prism_root', 'custom_march',
        'custom_abi', 'custom_hart_count', 'upload_protocol', 'upload_speed', 'upload_port',
        'monitor_speed', 'monitor_port',
    }
    environments = []
    for section in config.sections():
        if section == 'platformio':
            allowed = {'default_envs'}
        elif section == 'env' or section.startswith('env:'):
            allowed = environment_options
            environments.append(section)
        else:
            raise ValueError(f'Unsupported starter platformio.ini section [{section}]')
        for option in config[section]:
            if option not in allowed:
                raise ValueError(f'Unsupported starter option {section}.{option}; '
                                 'the package supports a single C file, map, ISA and hart-count options')
    if not any(section.startswith('env:') for section in environments):
        raise ValueError('Starter platformio.ini needs an [env:NAME] section')
    for section in environments:
        config[section]['platform'] = f'file://../{platform_name}.tar.gz'
        config.remove_option(section, 'custom_prism_root')
        if target is None:
            config[section]['custom_memory_map'] = 'memory.toml'
        else:
            # The bundled target replaces every map-only input.
            for option in ('custom_memory_map', 'custom_march', 'custom_abi', 'custom_hart_count'):
                config.remove_option(section, option)
            config[section]['custom_target'] = 'target'
    rendered = io.StringIO()
    config.write(rendered)
    return rendered.getvalue()


def build(output, memory_map=None, starter_project=None, soc=None):
    output = Path(output).resolve()
    template = ROOT / 'examples/platformio'
    project = Path(starter_project).resolve() if starter_project else template
    target = None
    target_files = {}  # starter-relative path -> bytes of the bundled --soc target
    starter_source = None  # rendered src/main.c; None packages the project's own
    if soc is not None:
        if memory_map is not None:
            raise ValueError('--soc supplies the memory map; remove --memory-map')
        from scripts.build.layout import Layout
        from scripts.build.software import boot_service
        from scripts.sdk import export_target
        with tempfile.TemporaryDirectory() as temporary:
            layout = Layout(Path(soc), build_root=Path(temporary) / 'layout')
            service = boot_service(layout)
            if Path(service['runtime']).resolve() != (ROOT / 'boot/runtime.toml').resolve():
                raise ValueError(f'{layout.config_path}: the package requires the bundled boot/runtime.toml')
            exported = Path(temporary) / 'target'
            target = export_target(layout, exported)
            target_files = {'target/' + path.relative_to(exported).as_posix(): path.read_bytes()
                            for path in sorted(exported.rglob('*')) if path.is_file()}
            soc_name = layout.config_path.name
            if starter_project is None:
                from scripts.sdk import starter, starter_gpio
                starter_source = starter(layout).encode()
                gpio = starter_gpio(layout)
                program = (f'`src/main.c` blinks bit 0 of the `{gpio["name"]}` GPIO bank. ' if gpio else
                           '`src/main.c` is an idle loop, because the SoC has no GPIO bank. ')
            else:
                program = '`src/main.c` is the application supplied with this starter. '
    elif memory_map is None:
        config = configparser.ConfigParser(interpolation=None)
        config.read(template / 'platformio.ini')
        maps = {(template / config[section]['custom_memory_map']).resolve()
                for section in config.sections() if section.startswith('env:')
                and 'custom_memory_map' in config[section]}
        if len(maps) != 1:
            raise ValueError('Starter needs one shared custom_memory_map or --memory-map')
        memory_map, = maps
    else:
        memory_map = Path(memory_map).resolve()
    if starter_source is None:
        starter_source = (project / 'src/main.c').read_bytes()
    from scripts.build.registers import copy_map
    from scripts.uart_upload import BOOT_SERVICE_BAUD
    if target is None:
        # Validate map geometry and register layouts before staging the release.
        from scripts.build.memory import generate
        with tempfile.TemporaryDirectory() as temporary:
            generate(memory_map.parent, {'memory': memory_map.name}, Path(temporary), rtl=False)
    platform = ROOT / 'firmware/platformio'
    metadata = json.loads((platform / 'platform.json').read_text())
    version = metadata['version']
    name = f"{metadata['name']}-{version}"
    ini = starter_config(project, name, target)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='prism-package-') as temporary:
        staging = Path(temporary)
        package = staging / name
        package.mkdir()
        stage_platform(package)
        tarball = staging / (name + '.tar.gz')
        archive(package, tarball)
        starter = staging / 'prism-firmware-example'
        (starter / 'src').mkdir(parents=True)
        (starter / 'src/main.c').write_bytes(starter_source)
        shutil.copyfile(platform / 'clangd.yaml', starter / '.clangd')
        if target is None:
            copy_map(memory_map, starter / 'memory.toml')
            hardware = (
                '`memory.toml` is the application map: edit it to match your hardware, then rebuild. '
                'It is not overwritten during builds. Every MMIO region generates BASE/BYTES macros; '
                'optional registers paths select bundled, editable component software descriptions for structs and masks. '
                'A region or description installs no device: use only the devices your bitstream has.\n\n')
            program = ('Each `PRISM_<REGION>` register pointer in `src/main.c` needs that region\'s '
                       'register description in `memory.toml`. ')
        else:
            for relative, data in target_files.items():
                destination = starter / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes(data)
            count = target['hart_count']
            harts = 'hart' if count == 1 else 'harts'
            hardware = (
                f'This application runs on a bitstream built from `{soc_name}` '
                f'with {count} {harts} and ISA `{target["compiler"]["march"]}`. '
                '`target/` holds that SoC\'s software target: the register bindings and interrupt names of its '
                'installed devices, the RAM map, compiler flags and runtime. Package a new starter after a '
                'hardware change.\n\n')
        (starter / 'platformio.ini').write_text(ini)
        (starter / 'README.md').write_text(
            '# Prism firmware starter\n\n'
            + hardware +
            f'Keep `{name}.tar.gz` next to this project directory. Install PlatformIO Core 6.1+ '
            'with Python 3.11+, then run `pio run` here. The pinned compiler is downloaded automatically.\n\n'
            'Program the FPGA separately. The boot service validates the transfer CRC and application '
            'header. Use a SoC with a compatible RAM layout and runtime, support for the instructions '
            'your application executes, and its devices at the expected addresses. Connect serial and reset. '
            'Upload with `pio run -t upload --upload-port DEVICE`; monitor with '
            f'`pio device monitor --port DEVICE --baud {BOOT_SERVICE_BAUD}`.\n\n'
            + program + 'To run another program, edit `src/main.c` and repeat the upload.\n\n'
            'See the platform package README for host, runtime and transport limitations, '
            'and its LICENSE for the terms.\n')
        bundle = staging / f'prism-firmware-starter-{version}.zip'
        with zipfile.ZipFile(bundle, 'w', compression=zipfile.ZIP_DEFLATED) as zipped:
            for path in [tarball, *sorted(starter.rglob('*'))]:
                if not path.is_file():
                    continue
                info = zipfile.ZipInfo(path.relative_to(staging).as_posix(), date_time=(1980, 1, 1, 0, 0, 0))
                info.external_attr = 0o644 << 16
                info.compress_type = zipfile.ZIP_DEFLATED
                zipped.writestr(info, path.read_bytes())
        checksums = staging / 'SHA256SUMS'
        checksums.write_text(''.join(f'{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n'
                                    for path in (tarball, bundle)))
        for source in (tarball, bundle, checksums):
            destination = output / source.name
            if destination.is_symlink() or (destination.exists() and not destination.is_file()):
                raise ValueError(f'Package output must be a regular file: {destination}')
        for source in (tarball, bundle, checksums):
            shutil.copyfile(source, output / source.name)
    return output / tarball.name, output / bundle.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT / 'build/platformio-dist')
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument('--soc', type=Path, help='SoC manifest whose software target, with installed-device bindings, the starter bundles')
    selection.add_argument('--memory-map', type=Path, help='authoritative map snapshot for the starter project')
    parser.add_argument('--starter-project', type=Path,
                        help='single-file C project containing platformio.ini and src/main.c')
    args = parser.parse_args()
    try:
        for path in build(args.output, args.memory_map, args.starter_project, soc=args.soc):
            print(path)
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f'{error}\n')


if __name__ == '__main__':
    import sys
    sys.path.insert(0, str(ROOT))
    main()
