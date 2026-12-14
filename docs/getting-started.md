# Install the tools

Clone Prism, install the tools your work needs and run a first simulation to check them.

## Before you start

- [Prism overview](../README.md)
- [Glossary](glossary.md)

## 1. Clone Prism

```sh
git clone https://github.com/nabudahab/Prism.git
cd Prism
```

Expect a `Prism` directory that holds `Makefile` and `configs/duo.toml`.
Run every command in the guides from this directory.

## 2. Install the tools

Install the tools for the work you plan. Each entry says what Prism requires:
the version CI tests, the variable that names another command, and the commands
that use the tool.

- **Python 3.11 or later** runs every `make` command through `python3`.
  [Install Python](https://www.python.org/downloads/).
  - **PySerial** lets `make upload` open the board's serial device. Install it
    for the `python3` that runs `make`. An application's `make upload` runs
    Prism's uploader in the Python that runs PlatformIO, so PySerial must be
    importable there too. Your account needs read and write access to the
    device; [find the port](uart_upload.md#1-upload-an-application).
    [Install PySerial](https://pyserial.readthedocs.io/en/latest/pyserial.html#installation).
  - **PlatformIO Core 6.1 or later**, running on Python 3.11 or later, builds
    applications. `make sdk` uses it to create an application, and `make`,
    `make upload` and `make monitor` inside the application run it. `PIO` names
    the command; the default is `pio`. CI tests 6.1.18.
    [Install PlatformIO Core](https://docs.platformio.org/en/stable/core/installation/index.html).
- **GNU Make** runs every command. [GNU Make](https://www.gnu.org/software/make/).
- **Verilator 5.020** checks manifests, elaborates RTL and builds simulations.
  `check`, `lint`, `sim`, `prove`, `benchmark`, `synth`, `route`, `gls`,
  `bitstream`, `sdk` and `editor-sv` use it. Prism builds its benches with Verilator's
  `--timing` option. `VERILATOR` names the command; the default is `verilator`.
  CI tests 5.020. [Install Verilator](https://verilator.org/guide/latest/install.html).
  - **A C++20 compiler** builds Verilator's simulation models for `sim` and
    `benchmark`, and Prism's Spike adapter. `CXX` names it; the default is
    `g++`. CI uses `g++-13`. [Install GCC](https://gcc.gnu.org/install/).
  - **ccache**, optional, reuses compiled C++ between model builds, checkouts
    and branches. Prism uses it when it is on `PATH`; set `OBJCACHE=` to build
    without it. [Install ccache](https://ccache.dev/download.html).
- **xPack GNU RISC-V Embedded GCC 15.2.0-1** builds the
  [boot service](glossary.md), test programs and applications. Repository
  commands need it for `sim` with `PROGRAM` or `APP`, for program cases,
  [C examples](manifests.md#shared-component-keys) and
  firmware-compiling [runners](test-catalog.md#runners) in a suite, for
  `benchmark`, and for `check`, `lint`, `sim`, `synth`, `route` and
  `bitstream` on a system manifest whose SoCs have a boot service. `prove`
  prints a failing program as assembly with it, and as hexadecimal without it.
  `CROSS_COMPILE` selects it ([step 3](#3-set-cross_compile)). CI tests
  15.2.0-1. [Install xPack RISC-V GCC](https://xpack-dev-tools.github.io/riscv-none-elf-gcc-xpack/docs/install/)
  from its [15.2.0-1 release](https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/tag/v15.2.0-1).
- **Git** clones Prism and fetches the pinned sources that
  [Use Hazard3](hazard3.md) and [Use SERV](serv.md) need.
  [Install Git](https://git-scm.com/book/en/v2/Getting-Started-Installing-Git).
- **AMD Vivado**, for FPGA work, with Artix-7 device support for the Nexys
  Video's `xc7a200tsbg484-1`, or Spartan-7 support for the Urbana's
  `xc7s50csga324-1`. `synth`, `route`, `gls`, `bitstream` and
  `program` use it, as does `sim` with `SIMULATOR=xsim`. Suites print `SKIP`
  for checks that need it when it is missing. `VIVADO`, `XVLOG`, `XELAB` and
  `XSIM` name its commands; the defaults are `vivado`, `xvlog`, `xelab` and
  `xsim`. Prism's results were measured with Vivado 2025.2; the code pins no
  version or edition.
  [Install Vivado](https://docs.amd.com/r/2025.2-English/ug973-vivado-release-notes-install-license/Installing-the-Vivado-Design-Suite-Tools).
  - **Cable drivers** let `make program` reach the board through JTAG.
    [Install cable drivers](https://docs.amd.com/r/2025.2-English/ug973-vivado-release-notes-install-license/Installing-Cable-Drivers).
- **Altera Quartus Prime Pro**, optional, runs SoC `synth`, `route` and `gls`
  for Altera platforms such as `PLATFORM=axc3000` (`TOOLCHAIN=quartus`) and
  programs `.sof` images (`PROGRAMMER=quartus`). `QUARTUS_ROOTDIR`,
  `QUARTUS_SH` and `QUARTUS_PGM` locate its tools; the defaults are `quartus_sh`
  and `quartus_pgm` on `PATH`.
- **Questa**, optional, runs SystemVerilog benches with `SIMULATOR=questa` (and
  `GUI=1` for waveforms) and simulates Quartus gate-level netlists in `gls`.
  Quartus `gls` supports Agilex families and needs a Questa installation with
  precompiled Altera primitive libraries. `QUESTA_BIN`, `VLIB`, `VLOG` and
  `VSIM` locate its tools; the defaults are `vlib`, `vlog` and `vsim` on `PATH`.
- **Placebo**, optional, places, routes and writes bitstreams with
  `TOOLCHAIN=placebo` or `TOOLCHAIN=vivado-placebo`, and synthesizes with
  `TOOLCHAIN=placebo`. It needs a compiled device graph with its `.nodes` index
  and a device database for the board's part. `PLACEBO` names the command; the
  default is `placebo`. `PLACEBO_GRAPH` and `PLACEBO_DB_ROOT` locate the device
  data ([FPGA toolchains](build-system.md#fpga-toolchains)). With its Yosys
  frontend, `PLACEBO_YOSYS` names Yosys; the default is `yosys`.
  [Install Yosys](https://yosyshq.readthedocs.io/projects/yosys/en/latest/getting_started/installation.html).
- **OpenXC7 tools**, optional, synthesize, place, route and write bitstreams
  with `TOOLCHAIN=openxc7` for 7-series parts: Yosys with the
  [yosys-slang](https://github.com/povik/yosys-slang) plugin, which
  [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build) includes;
  and the [openXC7 distribution](https://github.com/openXC7/distribution) of
  nextpnr-xilinx with its chip databases, the fasm2frames and xc7frames2bit
  tools of [Project X-Ray](https://github.com/f4pga/prjxray) and the
  [prjxray-db](https://github.com/openXC7/prjxray-db) device database.
  `YOSYS`, `NEXTPNR_XILINX`, `FASM2FRAMES` and `XC7FRAMES2BIT` name the
  commands; the defaults are their names. `OPENXC7_DB_ROOT` locates the
  device database, and `OPENXC7_CHIPDB` can name another chip database
  ([FPGA toolchains](build-system.md#fpga-toolchains)). Prism's SoC RTL does
  not yet synthesize through yosys-slang.
- **openFPGALoader**, optional, programs the board with
  `PROGRAMMER=openfpgaloader` and needs no Vivado installation.
  `OPENFPGALOADER` names the command; the default is `openFPGALoader`.
  [Install openFPGALoader](https://trabucayre.github.io/openFPGALoader/guide/install.html).
- **Spike**, for program comparisons, built at the revision that CI pins as
  `SPIKE_REVISION` in [its workflow](../.github/workflows/verification.yml).
  `SPIKE_ROOT` and `SPIKE_LIB` locate its headers and libraries. `sim` with
  `PROGRAM`, program cases and `benchmark` compare with it. Cases that compare
  with Spike print `SKIP` when it is missing.
  [Set up Spike](verification.md#set-up-spike).
- **riscv-formal and SymbiYosys**, optional, for `make prove`. `RISCV_FORMAL`
  locates a [riscv-formal](https://github.com/YosysHQ/riscv-formal) checkout at
  the revision that CI pins as `RISCV_FORMAL_REVISION` in
  [its workflow](../.github/workflows/verification.yml). `SBY` names SymbiYosys.
  Yosys with the yosys-slang plugin and the Bitwuzla solver come from the
  directory that holds SymbiYosys or from `PATH`; the
  [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build) release that
  the same workflow pins as `OSS_CAD_SUITE` contains them.
  [Prove a core's instructions](verification.md#prove-a-cores-instructions).
- **LLVM Snippy**, optional, for generating random RV32 instruction programs
  for differential verification alongside Spike. Install `llvm-snippy` on your
  `PATH` from [LLVM Snippy](https://github.com/syntacore/snippy) or its
  [releases](https://github.com/syntacore/snippy/releases). Runner integration
  for Snippy programs is work in progress ([roadmap](roadmap.md#planned-development)).

On Ubuntu 24.04, this command installs the packages that CI installs for Make,
the C++ compiler, ccache, Verilator and Python:

```sh
sudo apt-get install make g++-13 ccache verilator python3-venv
```

Then run:

```sh
make help
```

Expect `Usage: make <verb> [<manifest>] [VARIABLE=value]`, followed by Prism's
verbs and variables. This confirms that Make and Python can run Prism.

## 3. Set CROSS_COMPILE

`CROSS_COMPILE` is the prefix that Prism puts before `gcc`, `objcopy` and the
other RISC-V compiler commands:

- `make` commands run from the Prism directory, and the Make examples under
  `examples/`, use the prefix in `CROSS_COMPILE`. When it is unset, they use
  `riscv-none-elf-`, so `riscv-none-elf-gcc` must be on your `PATH`.
- Applications that `make sdk` creates build through Prism's PlatformIO
  platform. It uses the prefix in `CROSS_COMPILE` when it is set. When it is
  unset, the platform uses its pinned xPack 15.2.0-1 package, which it downloads
  and checks against the release's SHA-256 checksum when the package is missing.

Point `CROSS_COMPILE` at the xPack compiler you installed, so that repository
builds and applications use the same compiler. Every shell that builds Prism
needs the variable, so add these lines to your shell's startup file, such as
`~/.bashrc` for Bash
([Bash startup files](https://www.gnu.org/software/bash/manual/html_node/Bash-Startup-Files.html)),
with the path to the `bin` directory of your xPack installation:

```sh
export CROSS_COMPILE="$HOME/.local/xpack-riscv-none-elf-gcc-15.2.0-1/bin/riscv-none-elf-"
export CXX=g++-13
```

Keep the `CXX` line only when your C++ compiler is `g++-13`, which the Ubuntu
command above installs. Open a new shell, return to the Prism directory, then run:

```sh
make check configs/system.toml
```

`make check` validates the supplied system manifest and builds its boot service
with the compiler that `CROSS_COMPILE` selects. Expect a line naming the built
`boot-service/program.elf`, then `PASS check`.

## 4. Run a first simulation

```sh
make sim configs/duo.toml BENCH=ram_tb
```

`make sim` builds a [bench](glossary.md) with Verilator and runs it; `BENCH`
selects one bench. `configs/duo.toml` is the supplied SoC with two
[harts](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts),
which the [quickstart](nexys_video_quickstart.md) builds for a board. `ram_tb`
checks RAM reads, writes, timing and reset. Expect an `Output:` line naming the
run's directory, then nine `PASS ram_tb` lines, one for each [case](glossary.md) of the bench,
and an exit status of zero. When a case fails, open its log under that
directory, at `ram_tb/<case>/ram_tb.log`.

With a Nexys Video, follow the [quickstart](nexys_video_quickstart.md) to run
firmware on the board. Without a board,
[simulate an application](firmware.md#2-simulate-an-application) on this SoC, or
[check a hardware change](verification.md).
