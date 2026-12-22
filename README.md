# Prism

<img align="right" src="assets/prism-mark.svg" alt="Prism logo" width="128">

Build an RV32 microcontroller, simulate it, run it on an FPGA and upload independently built firmware.
Prism is a configurable SoC and microarchitecture framework in synthesizable SystemVerilog.

You need a Linux computer and a clone of this repository; CI tests Ubuntu 24.04.
A Digilent Nexys Video board is optional: simulation needs no board.

Start with [Install the tools](docs/getting-started.md), which clones Prism and runs a first simulation.
With a board, follow the [quickstart](docs/nexys_video_quickstart.md): it builds the supplied duo SoC,
which has two Base cores, for a Nexys Video, runs a blink program on it and adds hardware to it.
Without a board, [simulate an application](docs/firmware.md#2-simulate-an-application) on the same SoC,
then [change your hardware](docs/configuration.md) and [check the change](docs/verification.md).

Prism supplies five cores, Base, Singlecycle, Minor, Hazard3 and SERV; [Choose a core](docs/cores.md#choose-a-core) compares them.

## Documentation

| Task | Guide |
| --- | --- |
| Install the tools and run a first simulation | [Install the tools](docs/getting-started.md) |
| Look up a term | [Glossary](docs/glossary.md) |
| Build duo for a Nexys Video, run firmware and edit hardware | [Quickstart](docs/nexys_video_quickstart.md) |
| Change hardware, share memory among tiles or compose SoCs | [Configuration](docs/configuration.md) |
| Understand the build, look up commands or keys | [Build system](docs/build-system.md), [manifest keys](docs/manifests.md) |
| Understand connections | [Architecture](docs/architecture.md), [interfaces](docs/interfaces.md) |
| Choose, modify or add a core | [Cores](docs/cores.md), [Minor](docs/minor.md), [Hazard3](docs/hazard3.md), [SERV](docs/serv.md), [add a core](docs/adding-a-core.md) |
| Change memory or a fabric | [Memory](docs/memory.md) |
| Use built-in peripherals | [Timer, interrupts, GPIO, UART, SPI and PWM](docs/peripherals.md), [onboard buttons](docs/nexys_video_quickstart.md#4-edit-your-hardware) |
| Use other peripherals | [I2C](docs/i2c.md), [QSPI](docs/qspi.md), [watchdog](docs/watchdog.md), [ADC](docs/adc.md) |
| Copy RAM and send UART data with DMA | [DMA](docs/dma.md) |
| Test rays against boxes and triangles in hardware | [RayFlex](docs/rayflex.md) |
| Add a peripheral | [PWM walkthrough](docs/integration.md) |
| Build firmware and upload it | [Firmware](docs/firmware.md), [UART upload](docs/uart_upload.md) |
| Build hardware for a Nexys Video or RealDigital Urbana, or port a board | [FPGA](docs/fpga.md) |
| Check a change or measure a benchmark | [Verification](docs/verification.md), [bench lookup](docs/test-catalog.md) |
| Set up your editor for RTL and C | [Set up your editor](docs/development.md) |
| Contribute a change | [Contribute a change](docs/contributing.md) |
| See work in progress, planned work and known issues | [Roadmap](docs/roadmap.md) |

## Licence

Prism is distributed under the terms in [LICENSE](LICENSE).
[Hazard3](docs/hazard3.md), which Prism fetches as a submodule, keeps its own Apache-2.0 licence.
[SERV](docs/serv.md), also a submodule, keeps its own ISC licence.
[RayFlex](docs/rayflex.md#connect-it-to-board-pins), which the build fetches for a SoC that uses it, keeps its own BSD 3-Clause licence.
The Nexys Video pin constraints keep Digilent's [MIT licence](source/platform/nexys_video/pins/LICENSE).
The Urbana pin constraints list their RealDigital sources in [their notice](source/platform/urbana/pins/LICENSE).
The [LiteDRAM integration](source/platform/nexys_video/litedram/README.md)
includes upstream licences for the DDR controller and its calibration firmware.
