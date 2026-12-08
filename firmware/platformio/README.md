# Prism RISC-V PlatformIO tools

In a Prism source checkout, create an application from your system manifest, such as the supplied `configs/system.toml`. A SoC manifest also works and leaves out `prism_clocks.h`, the header with the clock rates. Run from the checkout root:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

Open the application folder in Zed or VS Code and edit `main.c`. SDK setup
resolves the core ISA, includes installed-device registers and interrupt sources,
bundles the runtime and PlatformIO tools, and prepares the compiler and editor
database. PlatformIO Core 6.1+ and Python 3.11+ are required.

Run `pio run` or `make` inside the application. PlatformIO installs the pinned
xPack GCC 15.2.0-1 archive for the host. An explicit
`CROSS_COMPILE` environment variable selects another GNU toolchain. Build output
is `.pio/build/prism/firmware.elf` and `firmware.bin`.

The generated `custom_target = sdk/target` supplies the ISA, RAM map, register
bindings and runtime. Re-run the SDK command after hardware changes. A firmware
starter packaged with `scripts/package_platformio.py --soc` carries the same
target in `target/` and sets `custom_target = target`. Application
sources are preserved; edited setup files produce a conflict report. Cleanup
preserves the SDK and editor settings. The application can be copied outside the
Prism checkout and built there.

A standalone map-only project sets `custom_memory_map`, `custom_march`,
`custom_abi` (optional) and `custom_hart_count` (default one). Set the hart
count to match the programmed boot service. Its headers declare every region
in the map, including regions with no installed device. A checkout project can
instead set `custom_soc`, which supplies all four values, the runtime and the
installed devices' bindings.

Program matching hardware and its boot service separately. Connect the direct
UART, close other monitors and reset into ROM. Run `make upload PORT=DEVICE`,
then `make monitor PORT=DEVICE`. Opening the port leaves the CPU running.
The standard transport uses PBL3 at 115200/8N1. UART bridges use the checkout's
bridge uploader and matching system descriptors.

ROM supplies stack setup, BSS clearing and trap dispatch. The SoC manifest's
hart count and RAM map must match the programmed boot service. Upload and restart clear BSS and restore initialized writable data from its uploaded
load copy. Reserve RAM for both copies of `.data` as well as BSS and the image.
Use `prism_irq_handlers.h` for named callbacks for routed devices and `trap.h`
for the timer, software and external fallback callbacks. Acknowledge each
enabled device before returning. `prism_drivers.h` includes the peripheral
drivers of each register layout in the target.
The package inventory travels with distributed SDKs.

The checkout's `docs/firmware.md` owns the application workflow and
`docs/uart_upload.md` owns upload and protocol details.
