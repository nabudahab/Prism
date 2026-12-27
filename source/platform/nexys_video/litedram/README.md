# Nexys Video LiteDRAM core

The standalone Artix-7 core drives the MT41K256M16 through a 16-bit DDR3 bus.
Its PLL takes the 100 MHz oscillator and supplies a 100 MHz user clock, two
400 MHz PHY clocks and a 200 MHz IDELAY reference. The internal VexRiscv runs
the LiteX BIOS from block ROM, initializes the chip, trains the byte lanes and
tests memory. The calibration CPU has a 16 MiB window. Prism has a separate
128-bit Wishbone user port spanning all 512 MiB. The board adapter maps
each 64-bit SoC write to half of a Wishbone word with a byte mask. The
[board guide](../README.md#ddr3-through-mig) covers read reuse and completion
timing. LiteDRAM's Wishbone bridge acknowledges a write when the controller takes
its data, so consecutive writes to different rows of one bank each wait for the
row change.

The [LiteX-Boards platform](https://github.com/litex-hub/litex-boards/blob/a443ff519498e9bc79467d6d7d5a208bf1fee793/litex_boards/platforms/digilent_nexys_video.py)
supplies the pin order, termination and Bank 35 reference voltage. Its
[board target](https://github.com/litex-hub/litex-boards/blob/a443ff519498e9bc79467d6d7d5a208bf1fee793/litex_boards/targets/digilent_nexys_video.py)
identifies the module and PHY. The board has one permanently selected rank.
The wrapper leaves the generated chip-select output open.

## Reproduce the generated files

Hardware builds use the files in `upstream/`. To regenerate them, use Python
3.10, Git and the xPack RISC-V GCC 15.2.0-1 toolchain on `PATH`. Run these
commands from the Prism root. The editable installs keep the LiteX and
LiteDRAM Git revisions visible to the firmware builder. The generated header
prints the LiteX revision in Git's abbreviated form, so `core.abbrev` fixes its
length for the checksums.

```sh
python3.10 -m venv local/litedram-env
local/litedram-env/bin/pip install -r source/platform/nexys_video/litedram/requirements.txt
git -C local/litedram-env/src/litex config core.abbrev 7
export PATH="$PWD/local/litedram-env/bin:$PATH"
PYTHONHASHSEED=0 python source/platform/nexys_video/litedram/generate.py local/litedram-build
(cd source/platform/nexys_video/litedram/upstream && sha256sum -c ../SHA256SUMS)
```

Expect matching hashes for the controller, its timing constraints, the two
memory initialization files and the VexRiscv RTL. The generator copies
VexRiscv from the pinned CPU data package. Licences for the generated hardware,
CPU and linked calibration firmware are in `upstream/`.

## Test the board adapter in Verilator

```sh
make sim source/platform/nexys_video/litedram/tb/simulation.toml
```

Expect both `litedram_port_tb` and `nexys_video_litedram_tb` to pass. The
port bench checks burst reuse, write masks, error replies and delayed
responses across a warm reset. The board wrapper bench drives calibration,
clock lock and memory responses through a digital model of the generated core. The
[board test](../../../../docs/fpga.md#use-ddr3-on-the-nexys-video)
exercises the generated PHY, its calibration firmware and the memory device.
