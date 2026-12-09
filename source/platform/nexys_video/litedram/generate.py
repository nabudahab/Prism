"""Regenerate the standalone hardware with the pinned generator and xPack GCC."""
import os
from pathlib import Path
import shutil
import sys
import time
from types import SimpleNamespace

from litedram import gen
from litex.gen.fhdl import verilog
from pythondata_cpu_vexriscv import data_file


def main():
    component = Path(__file__).resolve().parent
    destination = component / 'upstream'
    build = Path(sys.argv[1]).resolve()
    if os.environ.get('PYTHONHASHSEED') != '0':
        sys.exit('Set PYTHONHASHSEED=0 before starting the generator')
    os.environ.update(SOURCE_DATE_EPOCH='0', TZ='UTC', LITEX_ENV_CC_TRIPLE='riscv-none-elf')
    time.tzset()
    # LiteX uses wall time for Verilog banner comments, independently of its BIOS epoch.
    verilog.time = SimpleNamespace(time=lambda: 0)
    # The hierarchy comment enumerates black boxes in host object identity order.
    verilog._generate_hierarchy = lambda top: ''
    sys.argv = ['litedram_gen', str(component / 'core.yml'), '--output-dir', str(build),
                '--name', 'prism_litedram']
    gen.main()
    for suffix in ('.v', '.xdc', '_rom.init', '_sram.init'):
        filename = 'prism_litedram' + suffix
        shutil.copyfile(build / 'gateware' / filename, destination / filename)
    shutil.copyfile(data_file('VexRiscv_Min.v'), destination / 'VexRiscv_Min.v')


if __name__ == '__main__':
    main()
