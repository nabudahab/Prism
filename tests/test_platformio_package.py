"""Check release inventory validation independently of installed build tools.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_platformio_package"""
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

from tests.soc_inputs import fixture_input, fixture_path, soc_text


class CompilerPackageTests(unittest.TestCase):
    """Verify toolchain archive checksum checks and selection of an external compiler."""

    def test_managed_archive_checksum_and_external_toolchain_selection(self):
        import os
        import runpy
        import sys
        import types
        from unittest.mock import Mock, patch

        class PlatformBase:
            def configure_default_packages(self, options, targets):
                return self.packages

        modules = {
            'platformio': types.ModuleType('platformio'),
            'platformio.platform': types.ModuleType('platformio.platform'),
            'platformio.platform.base': types.SimpleNamespace(PlatformBase=PlatformBase),
            'platformio.util': types.SimpleNamespace(get_systype=lambda: 'linux_x86_64'),
        }
        path = Path(__file__).resolve().parents[1] / 'firmware/platformio/platform.py'
        with patch.dict(sys.modules, modules):
            platform = runpy.run_path(str(path))
        selected = platform['PrismriscvPlatform']()
        selected.packages = {'toolchain-riscv-xpack': {'optional': True, 'version': '15.2.0'}}
        with patch.dict(os.environ, CROSS_COMPILE=''):
            packages = selected.configure_default_packages({}, [])
        compiler = packages['toolchain-riscv-xpack']
        self.assertFalse(compiler['optional'])
        self.assertTrue(compiler['version'].endswith('15.2.0-1-linux-x64.tar.gz'))
        with patch.dict(os.environ, CROSS_COMPILE='/external/riscv-'):
            self.assertTrue(selected.configure_default_packages({}, [])['toolchain-riscv-xpack']['optional'])
        for host in ('linux_aarch64', 'darwin_arm64', 'darwin_x86_64', 'windows_amd64'):
            self.assertIn('/v15.2.0-1/', platform['toolchain_archive'](host))
        with self.assertRaisesRegex(ValueError, 'set CROSS_COMPILE'):
            platform['toolchain_archive']('unsupported_host')

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / 'compiler.tar.gz'
            archive.write_bytes(b'compiler archive')
            checksum = root / 'compiler.tar.gz.sha'
            checksum.write_text(hashlib.sha256(archive.read_bytes()).hexdigest() + '  compiler.tar.gz')
            manager = Mock()
            manager.get_package.return_value = None
            manager.download.side_effect = lambda url: checksum if url.endswith('.sha') else archive

            def unpack(source, output):
                (Path(output) / 'xpack-riscv-none-elf-gcc-15.2.0-1').mkdir()

            def install(uri, spec):
                manifest = json.loads((Path(uri.removeprefix('file://')) / 'package.json').read_text())
                self.assertEqual(manifest['version'], '15.2.0')
                self.assertEqual(manifest['name'], 'toolchain-riscv-xpack')
                self.assertEqual(spec.uri, compiler['version'])
                return 'installed'

            manager.unpack.side_effect = unpack
            manager.install_from_uri.side_effect = install
            selected.pm = manager
            selected.get_package_spec = lambda name: types.SimpleNamespace(uri=compiler['version'])
            with patch.dict(os.environ, CROSS_COMPILE=''):
                self.assertEqual(selected.install_package('toolchain-riscv-xpack'), 'installed')
                checksum.write_text('0' * 64 + '  compiler.tar.gz')
                with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
                    selected.install_package('toolchain-riscv-xpack')
            self.assertEqual(manager.unpack.call_count, 1)
            self.assertEqual(manager.install_from_uri.call_count, 1)
            self.assertEqual(manager.unlock.call_count, 2)


class ReleaseAssemblyTests(unittest.TestCase):
    """Keep SDK archives reproducible while allowing an editable starter map."""

    def test_default_map_follows_the_shipped_starter_declaration(self):
        import shutil
        import zipfile
        from unittest.mock import patch
        from scripts import package_platformio
        from scripts.build.registers import copy_map

        with tempfile.TemporaryDirectory() as directory:
            checkout = Path(directory)
            root = package_platformio.ROOT
            for name in ('firmware', 'scripts', 'boot', 'LICENSE'):
                (checkout / name).symlink_to(root / name, target_is_directory=True)
            project = checkout / 'examples/platformio'
            shutil.copytree(root / 'examples/platformio', project, ignore=shutil.ignore_patterns('.pio'))
            memory = project / 'custom-layout.toml'
            copy_map(fixture_input('scalar', 'memory'), memory)
            config = project / 'platformio.ini'
            import re
            text, count = re.subn(r'^custom_memory_map = [^\n]+',
                                  f'custom_memory_map = {memory.name}', config.read_text(), flags=re.M)
            self.assertEqual(count, 1)
            config.write_text(text)
            with patch.object(package_platformio, 'ROOT', checkout):
                _, bundle = package_platformio.build(checkout / 'release')
            with zipfile.ZipFile(bundle) as zipped:
                self.assertEqual(zipped.read('prism-firmware-example/memory.toml'), memory.read_bytes())

    def test_reader_owned_starter_is_packaged(self):
        from scripts.package_platformio import build
        import zipfile
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            project = root / 'application'
            (project / 'src').mkdir(parents=True)
            source = b'int main(void) { return 7; }\n'
            (project / 'src/main.c').write_bytes(source)
            (project / 'platformio.ini').write_text(
                '[env:reader]\nplatform = symlink://framework\n'
                'custom_memory_map = reader-map.toml\ncustom_march = rv32i_zicsr_zifencei\n')
            _, bundle = build(root / 'release', starter_project=project)
            with zipfile.ZipFile(bundle) as zipped:
                self.assertEqual(zipped.read('prism-firmware-example/src/main.c'), source)
                ini = zipped.read('prism-firmware-example/platformio.ini').decode()
                self.assertIn('[env:reader]', ini)

    def test_starter_ini_spacing_and_path_options_are_checked_before_publication(self):
        from scripts.package_platformio import build
        import zipfile
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            project = root / 'application'
            (project / 'src').mkdir(parents=True)
            (project / 'src/main.c').write_text('int main(void) { return 0; }\n')
            ini = project / 'platformio.ini'
            ini.write_text('[env:spaced]\nplatform=symlink://elsewhere\n'
                           'custom_memory_map=elsewhere.toml\n'
                           'custom_prism_root=../private\ncustom_march=rv32i_zicsr_zifencei\n')
            _, bundle = build(root / 'release', starter_project=project)
            with zipfile.ZipFile(bundle) as zipped:
                packaged = zipped.read('prism-firmware-example/platformio.ini').decode()
            self.assertIn('platform = file://../prism-riscv-', packaged)
            self.assertIn('custom_memory_map = memory.toml', packaged)
            self.assertNotIn('custom_prism_root', packaged)
            self.assertNotIn('elsewhere', packaged)
            for option in ('custom_target', 'custom_runtime', 'extra_scripts',
                           'lib_extra_dirs', 'build_flags', 'src_dir'):
                with self.subTest(option=option):
                    ini.write_text('[env:custom]\nplatform=local\ncustom_march=rv32i_zicsr_zifencei\n'
                                   f'{option}=../not-bundled\n')
                    output = root / ('rejected-' + option)
                    with self.assertRaisesRegex(ValueError, option):
                        build(output, starter_project=project)
                    self.assertFalse(output.exists())

    def test_release_is_reproducible_and_map_stays_outside_sdk(self):
        from scripts.package_platformio import build, ROOT
        from scripts.build.registers import copy_map
        import zipfile
        metadata = json.loads((ROOT / 'firmware/platformio/platform.json').read_text())
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / 'one'
            package_name = f"{metadata['name']}-{metadata['version']}"
            sentinels = []
            for name in (package_name, 'prism-firmware-example', 'unrelated'):
                path = output / name / 'edited.txt'
                path.parent.mkdir(parents=True)
                path.write_text('application edits\n')
                sentinels.append(path)
            first, bundle = build(output)
            contents = [first.read_bytes(), bundle.read_bytes()]
            self.assertEqual(contents, [path.read_bytes() for path in build(output)])
            self.assertTrue(all(path.read_text() == 'application edits\n' for path in sentinels))
            self.assertEqual({path.name for path in output.iterdir()},
                             {package_name, 'prism-firmware-example', 'unrelated',
                              first.name, bundle.name, 'SHA256SUMS'})
            fresh = root / 'two'
            archives = build(fresh)
            self.assertEqual(contents, [path.read_bytes() for path in archives])
            self.assertEqual({path.name for path in fresh.iterdir()},
                             {*(path.name for path in archives), 'SHA256SUMS'})
            self.assertTrue(all(path.is_file() for path in fresh.iterdir()))
            with tarfile.open(first) as archive:
                payload = {}
                for member in archive.getmembers():
                    name = PurePosixPath(member.name)
                    self.assertFalse(name.is_absolute() or '..' in name.parts)
                    self.assertTrue(member.isfile())
                    self.assertFalse('__pycache__' in name.parts or '.git' in name.parts or name.suffix == '.pyc')
                    relative = name.as_posix()
                    self.assertNotIn(relative, payload)
                    payload[relative] = archive.extractfile(member).read()
                self.assertFalse(any(name.endswith('memory.toml') for name in payload))
                release = json.loads(payload.pop('release-info.json'))
                self.assertEqual(release['version'], metadata['version'])
                self.assertEqual(json.loads(payload['platform.json'])['version'], release['version'])
                # The package carries the repository licence and its SPDX identifier from platform.json.
                self.assertEqual(release['license'], metadata['license'])
                self.assertEqual(payload['LICENSE'], (ROOT / 'LICENSE').read_bytes())
                self.assertEqual(release['files'], {name: hashlib.sha256(data).hexdigest()
                                                   for name, data in payload.items()})
                required = {
                    'platform.json', 'builder/main.py', 'platform.py', 'clangd.yaml',
                    'sdk/scripts/software_target.py', 'sdk/scripts/uart_upload.py',
                    'sdk/scripts/compile_commands.py', 'sdk/scripts/build/isa.py',
                    'sdk/scripts/build/memory.py', 'sdk/scripts/build/registers.py',
                    'sdk/firmware/include/riscv.h', 'sdk/boot/linker.ld', 'sdk/boot/image.S',
                    'sdk/boot/image.h', 'sdk/boot/irq.c', 'sdk/boot/trap.h',
                    'sdk/firmware/include/trap_causes.h', 'sdk/boot/runtime.toml',
                }
                self.assertFalse(required - payload.keys(), required - payload.keys())
            custom_map = root / 'memory.toml'
            copy_map(fixture_input('scalar', 'memory'), custom_map)
            # A synthetic reservation changes the starter map without replacing a supplied device.
            custom_map.write_text(custom_map.read_text() +
                '\nfixture_device = { base = 0x40200000, bytes = 0x1000 }\n')
            updated, updated_bundle = build(root / 'three', custom_map)
            self.assertEqual(first.read_bytes(), updated.read_bytes())
            with zipfile.ZipFile(updated_bundle) as zipped:
                self.assertEqual(zipped.read('prism-firmware-example/memory.toml'), custom_map.read_bytes())

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_soc_starter_bundles_the_sdk_target_with_installed_device_names(self):
        import configparser
        import zipfile
        from scripts.build.layout import Layout
        from scripts.package_platformio import build, ROOT
        from scripts.sdk import export_target

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            # The renamed instance keeps gpio_a's region and interrupt under its SoC name.
            text = soc_text(fixture_path('scalar'))
            anchor = '[peripherals.gpio_a]'
            self.assertEqual(text.count(anchor), 1)
            manifest = root / 'renamed.toml'
            manifest.write_text(text.replace(anchor, '[peripherals.panel]\nregion = "gpio_a"\ninterrupt = "gpio_a"'))
            layout = Layout(manifest, build_root=root / 'layout')
            expected = root / 'sdk-target'
            export_target(layout, expected)
            _, bundle = build(root / 'release', soc=manifest)
            project = 'prism-firmware-example/'
            with zipfile.ZipFile(bundle) as zipped:
                names = set(zipped.namelist())
                packaged = {name.removeprefix(project + 'target/'): zipped.read(name)
                            for name in names if name.startswith(project + 'target/')}
                self.assertEqual(packaged, {path.relative_to(expected).as_posix(): path.read_bytes()
                                            for path in expected.rglob('*') if path.is_file()})
                self.assertNotIn(project + 'memory.toml', names)
                config = configparser.ConfigParser(interpolation=None)
                config.read_string(zipped.read(project + 'platformio.ini').decode())
                readme = zipped.read(project + 'README.md').decode()
                source = zipped.read(project + 'src/main.c').decode()
                zipped.extractall(root / 'unpacked')
            header = packaged['prism_memory_map.h'].decode()
            self.assertIn('#define PRISM_PANEL_BASE ', header)
            self.assertIn('#define PRISM_IRQ_PANEL_CLAIM_ID ', header)
            self.assertNotIn('#define PRISM_GPIO_A_BASE ', header)
            self.assertIn('panel_irq_handler', packaged['prism_irq_handlers.h'].decode())
            # Installed devices' drivers travel with the target and link into the starter below.
            self.assertTrue(json.loads(packaged['software-target.json'])['drivers'])
            self.assertIn('prism_drivers.h', packaged)
            descriptor = packaged['software-target.json'].decode()
            self.assertNotIn(str(ROOT), descriptor)
            self.assertNotIn(directory, descriptor)
            environment = config['env:prism']
            self.assertEqual(environment['custom_target'], 'target')
            for option in ('custom_memory_map', 'custom_march', 'custom_abi', 'custom_hart_count'):
                self.assertNotIn(option, environment)
            compiler = layout.software_target['compiler']
            count = layout.config.get('num_tiles', 1)
            self.assertEqual(json.loads(descriptor)['hart_count'], count)
            for value in (manifest.name, compiler['march'], f'{count} hart'):
                self.assertIn(value, readme)
            # The starter names the installed bank, so it builds against the target.
            self.assertIn('PRISM_PANEL->', source)
            self.assertNotIn('PRISM_GPIO_A', source)
            self.assertIn('`src/main.c` blinks bit 0 of the `panel` GPIO bank.', readme)
            gcc = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'
            with self.subTest('the packaged starter links'):
                if shutil.which(gcc) is None:
                    self.skipTest('RISC-V GCC unavailable')
                starter = root / 'unpacked' / project
                generated = starter / 'target'
                runtime = [generated / name for name in json.loads(descriptor)['runtime']['sources']]
                result = subprocess.run([gcc, '-march=' + compiler['march'], '-mabi=' + compiler['abi'],
                                         '-ffreestanding', '-msmall-data-limit=0', '-mno-relax', '-nostdlib',
                                         '-I', generated, '-L', generated, '-T', generated / 'linker.ld',
                                         starter / 'src/main.c', *runtime, '-lgcc', '-o', root / 'starter.elf'],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_soc_and_explicit_memory_map_are_mutually_exclusive(self):
        from scripts.package_platformio import build, ROOT
        manifest = fixture_path('coherent_pair')
        memory = fixture_input('coherent_pair', 'memory')
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'release'
            with self.assertRaisesRegex(ValueError, 'remove --memory-map'):
                build(output, memory, soc=manifest)
            result = subprocess.run([sys.executable, ROOT / 'scripts/package_platformio.py',
                                     '--soc', manifest, '--memory-map', memory, '--output', output],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('not allowed with argument', result.stderr)
            self.assertFalse(output.exists())

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_soc_requires_boot_service_using_bundled_runtime(self):
        from scripts.package_platformio import build, ROOT

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'soc.toml'
            output = root / 'release'
            parent = fixture_path('coherent_pair')
            manifest.write_text(f'extends = "{parent}"\nboot_service = false\n')
            with self.assertRaisesRegex(ValueError, 'needs a SoC with a boot service'):
                build(output, soc=manifest)
            service = fixture_input('coherent_pair', 'boot_service')
            copied = root / 'boot'
            shutil.copytree(service.parent, copied)
            (root / 'firmware').symlink_to(ROOT / 'firmware', target_is_directory=True)
            manifest.write_text(f'extends = "{parent}"\nboot_service = "{copied / service.name}"\n')
            with self.assertRaisesRegex(ValueError, 'requires the bundled boot/runtime.toml'):
                build(output, soc=manifest)
            self.assertFalse(output.exists())


if __name__ == '__main__':
    unittest.main()
