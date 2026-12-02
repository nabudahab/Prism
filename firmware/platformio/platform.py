"""Select the xPack compiler archive unless CROSS_COMPILE supplies the tools."""
from platformio.platform.base import PlatformBase
from platformio.util import get_systype
import hashlib
import json
import os
from pathlib import Path
import tempfile

TOOLCHAIN_RELEASE = '15.2.0-1'


def toolchain_archive(system):
    """Map PlatformIO host names to the published xPack release archives."""
    hosts = {
        'linux_x86_64': 'linux-x64.tar.gz',
        'linux_aarch64': 'linux-arm64.tar.gz',
        'darwin_x86_64': 'darwin-x64.tar.gz',
        'darwin_arm64': 'darwin-arm64.tar.gz',
        'windows_amd64': 'win32-x64.zip',
    }
    if system not in hosts:
        raise ValueError(f'xPack GCC has no archive for {system}; set CROSS_COMPILE')
    return ('https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/'
            f'download/v{TOOLCHAIN_RELEASE}/xpack-riscv-none-elf-gcc-{TOOLCHAIN_RELEASE}-{hosts[system]}')


class PrismriscvPlatform(PlatformBase):
    """Let PlatformIO use either the supplied GNU prefix or a verified xPack release."""
    def configure_default_packages(self, options, targets):
        compiler = self.packages['toolchain-riscv-xpack']
        compiler['optional'] = bool(os.environ.get('CROSS_COMPILE'))
        if not compiler['optional']:
            compiler['version'] = toolchain_archive(get_systype())
        return super().configure_default_packages(options, targets)

    def install_package(self, name, spec=None, force=False):
        if name != 'toolchain-riscv-xpack' or os.environ.get('CROSS_COMPILE'):
            return super().install_package(name, spec, force)
        spec = spec or self.get_package_spec(name)
        # Hold the package-manager lock from the reuse check through installation.
        self.pm.lock()
        try:
            installed = self.pm.get_package(spec)
            if installed and not force:
                return installed
            checksum_file = self.pm.download(spec.uri + '.sha')
            checksum = Path(checksum_file).read_text().split()[0]
            archive = self.pm.download(spec.uri)
            with open(archive, 'rb') as source:
                if hashlib.file_digest(source, 'sha256').hexdigest() != checksum:
                    raise ValueError('xPack GCC archive SHA-256 mismatch')
            with tempfile.TemporaryDirectory(prefix='prism-xpack-') as temporary:
                self.pm.unpack(archive, temporary)
                root = Path(temporary) / f'xpack-riscv-none-elf-gcc-{TOOLCHAIN_RELEASE}'
                # xPack archives need a PlatformIO manifest before installation.
                (root / 'package.json').write_text(json.dumps({
                    'name': name, 'version': TOOLCHAIN_RELEASE.split('-')[0],
                    'description': f'xPack GNU RISC-V Embedded GCC {TOOLCHAIN_RELEASE}',
                }))
                return self.pm.install_from_uri(root.as_uri(), spec)
        finally:
            self.pm.memcache_reset()
            self.pm.unlock()
