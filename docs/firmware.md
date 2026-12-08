# Build and run firmware

Build, upload, simulate, extend and package a C application for your [software target](glossary.md).

## Before you start

- [Install the tools](getting-started.md#2-install-the-tools)
- [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile)
- [Your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- For the steps that upload: [a programmed board](nexys_video_quickstart.md#2-build-and-program-the-fpga)

## 1. Build and upload an application

Create the application, or refresh the one that the
[quickstart](nexys_video_quickstart.md#3-build-and-upload-blink) created:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`. A refresh keeps
`main.c` and your other sources. The application holds:

| Path | Contents |
| --- | --- |
| `main.c` | Your program; add other sources beside it |
| `sdk/target/` | Register and [clock-rate](#clock-rates) headers, peripheral drivers, linker script and runtime for your SoC |
| `sdk/platform/` | PlatformIO platform and uploader |
| `platformio.ini`, `Makefile` | Build, upload and monitor settings |
| `.clangd`, `.vscode/`, `compile_commands.json` | Editor settings |

Build it from the repository root:

```sh
make -C local/blink
```

Expect `local/blink/.pio/build/prism/firmware.elf` and `firmware.bin`. The
Makefile runs `pio run`; [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile)
explains which compiler Prism's PlatformIO platform uses.

The rest of this step needs a programmed board. [Find J13's device](uart_upload.md#1-upload-an-application),
close serial monitors, and press and release CPU_RESETN so
[hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts)
0 waits in the [boot service](glossary.md). Replace `YOUR_DEVICE` below:

```sh
make -C local/blink upload PORT=/dev/serial/by-id/YOUR_DEVICE
```

Expect `Uploaded and CRC-verified N bytes; application is starting.` The upload
rebuilds changed sources first. To read the application's UART output, run
[PlatformIO's device monitor](https://docs.platformio.org/en/stable/core/userguide/device/cmd_monitor.html)
at 115200 baud:

```sh
make -C local/blink monitor PORT=/dev/serial/by-id/YOUR_DEVICE
```

To see output from the first byte, upload and monitor with one repository command
instead. It also checks the image against the target that your bitstream build recorded:

```sh
make upload configs/system.toml APP=local/blink/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Expect the same upload line, then the application's output. Press Ctrl-C to stop
monitoring. This command needs [PySerial](uart_upload.md#1-upload-an-application).
Use [UART recovery](uart_upload.md#2-recover-an-upload) if an upload fails.

## 2. Simulate an application

Simulation runs your application on your SoC's RTL, so it needs no board. It uses
the application from step 1. Replace `local/blink/main.c` with this program, which
prints a greeting and then blinks LED 0:

```c
#include <stdint.h>
#include "prism_memory_map.h"

int main(void)
{
    const char *text = "Hello from Prism!\r\n";
    while (*text) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = (uint8_t)*text++;
    }
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 1u;
    for (;;) {
        PRISM_GPIO_A->toggle = 1u;
        for (volatile uint32_t delay = 0; delay < 1000000u; ++delay) {
        }
    }
}
```

```sh
make -C local/blink
make sim configs/duo.toml APP=local/blink/.pio/build/prism/firmware.elf EXPECT='Hello from Prism!'
```

Expect `PASS: application UART EXPECT matched`.
`APP` preloads RAM and starts the application through the boot service's restart
entry, so the run checks execution rather than UART transfer. The application
finds the UART at 115200 baud, as after an upload. After a [watchdog reset](watchdog.md#what-a-watchdog-reset-keeps),
the UART follows the [retained restart rules](#runtime-requirements).
`TIMEOUT_MS` sets the simulated limit; the default is 100 ms. The simulator
process also stops after 300 seconds of host time, so a long simulated timeout
can end on the host deadline first.
On a multi-hart SoC such as yours, give `EXPECT`. Completion without it needs
every hart in a final WFI with interrupts masked
([program completion](verification.md#write-a-test-program)), and the boot service
parks the second hart with software interrupts enabled.
Applications that read board pins need a [bench](glossary.md) that drives those inputs.
Add `PROFILE=1` to measure cycles and stalls on each hart with a probe.
Hart 0 must have a probe. Its first retirement in RAM starts the measurement for all harts. See [Profile stalls and compare runs](verification.md#profile-stalls-and-compare-runs).

On the board, upload this program with the `MONITOR=1` command from step 1 to
see the greeting.

## 3. Handle interrupts

The boot service takes each interrupt and calls the [callback](#interrupt-callbacks)
your application defines for it: `timer_irq_handler` for the timer, and
`<name>_irq_handler` for an installed device such as `gpio_a`. Clear the event
inside the callback. Timer and external interrupt levels reach both of your harts,
so enable a source only on the hart that services it; the second hart starts with
only software interrupts enabled.

For timer-driven blinking, replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_clocks.h"
#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"

static uint64_t time_now(void)
{
    uint32_t high;
    uint32_t low;
    uint32_t check;
    do {
        high = PRISM_TIMER->mtime_high;
        low = PRISM_TIMER->mtime_low;
        check = PRISM_TIMER->mtime_high;
    } while (high != check);
    return ((uint64_t)high << 32) | low;
}

static void arm_timer(void)
{
    uint64_t deadline = time_now() + PRISM_TIMER_CLOCK_HZ / 2u; // 0.5 s
    PRISM_TIMER->mtimecmp_low = UINT32_MAX;
    PRISM_TIMER->mtimecmp_high = (uint32_t)(deadline >> 32);
    PRISM_TIMER->mtimecmp_low = (uint32_t)deadline;
}

void timer_irq_handler(void)
{
    PRISM_GPIO_A->toggle = 1u;
    arm_timer();
}

int main(void)
{
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 1u;
    arm_timer();
    csr_set(mie, UINT32_C(1) << IRQ_TIMER);
    csr_set(mstatus, 8u); // mstatus.MIE is bit 3
    for (;;) {
        wfi();
    }
}
```

Build and upload it as in [step 1](#1-build-and-upload-an-application).
Expect LED 0 to toggle every half second. MTIME counts the timer's clock,
`PRISM_TIMER_CLOCK_HZ`, so the interval is independent of the CPU clock.
High/low/high reads handle counter rollover; the compare update avoids an intermediate early deadline.

For a device, define its `<name>_irq_handler` from `prism_irq_handlers.h`, then
enable the device's event, its interrupt-controller source with
`PRISM_IRQ_<NAME>_MASK`, `mie.MEIE` and `mstatus.MIE`.
[Interrupts](peripherals.md#interrupts) explains the macros, and the
[interrupt controller example](peripherals.md#interrupt-controller) toggles LEDs
from GPIO A edges. On Hazard3 with XH3IRQ enabled, also run
`csr_write(0xbe0, 1u << 16)` to enable its native external input 0.

## 4. Run code on both harts

Your SoC has two harts, so `PRISM_HART_COUNT` is 2 in `prism_memory_map.h`.
Hart 0 runs `main`; hart 1 waits in the boot service until software raises its
software interrupt. In this program, `main` stores a function and its argument in
`mailbox[1]`, a RAM entry that hart 1 reads, and then wakes hart 1. Hart 1's
`software_irq_handler` runs the function. Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"

typedef struct {
    void (*worker)(uint32_t);
    uint32_t arg;
} mailbox_t;

static volatile mailbox_t mailbox[PRISM_HART_COUNT];
static volatile uint32_t result;
static volatile uint32_t done;

static void worker(uint32_t arg)
{
    result = arg + 1;
    fence();
    done = 1;
}

void software_irq_handler(void)
{
    uint32_t hart = csr_read(mhartid);
    mailbox[hart].worker(mailbox[hart].arg);
}

int main(void)
{
    mailbox[1].worker = worker;
    mailbox[1].arg = 41;
    prism_wake_hart(1);
    while (!done) {
    }
    fence();
    PRISM_GPIO_A->output = result;
    PRISM_GPIO_A->output_enable = 0xff;
    for (;;) {
        wfi();
    }
}
```

Build and upload it as in [step 1](#1-build-and-upload-an-application).
Expect LEDs 1, 3 and 5 to light: GPIO A holds 42 once the worker finishes.
Keep a mailbox entry unchanged until its worker completes. The worker fences
before publishing `done`, and `main` fences after observing it before reading
`result`; `prism_wake_hart` fences before it raises the software interrupt.
[Multi-hart applications](#multi-hart-applications) gives the wake rules.

## 5. Refresh the SDK

After changing the core ISA, hart count, memory map, installed peripherals or clocks, run:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
make -C local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`, then a build with
the refreshed headers. Setup preserves `main.c` and other application sources.
It reports edited setup files before replacing anything; move the named files
aside, refresh the SDK and merge your settings afterward.
Rebuild and program matching hardware using the [rebuild table](configuration.md#after-a-hardware-change).

The SDK exports register bindings, interrupt macros and handler names for
installed peripherals only; [regions](memory.md#memory-map-rules) alone create no
bindings. [C names](peripherals.md#c-names) lists each name and where it comes from.

The application contains its PlatformIO platform, uploader and runtime. Copy the
whole directory to another machine with PlatformIO Core 6.1+ and Python 3.11+.
The destination builds and uploads without a Prism checkout, using the compiler
that [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile) describes for applications.

`make -C local/blink clean` runs PlatformIO's clean target. Prism keeps the SDK
in `sdk/` and the editor settings at the application root, outside PlatformIO's
build directory. Repository `make clean` leaves applications under `local/` and
outside the checkout in place.

## 6. Use the peripheral drivers

The SDK carries a C driver for each kind of device your SoC installs.
`prism_drivers.h` includes all of them. Each driver function takes the device's
register pointer, such as `PRISM_UART` or `PRISM_GPIO_A`, so GPIO banks share one driver.
Replace `local/blink/main.c` with this program, which prints through the UART
driver, starts a PWM wave and counts three timer interrupts:

```c
#include <stdint.h>
#include "prism_drivers.h"
#include "riscv.h"
#include "trap.h"

// Print through the UART driver, light GPIO A, start a 20-kHz PWM wave on
// channel 0 and count three timer interrupts. Needs uart, gpio_a, pwm and
// timer, as configs/duo.toml installs them; the timer counts a 100-MHz
// peripheral clock.
#define TICK_CLOCKS 100000u // 1 ms at 100 MHz

static volatile uint32_t ticks;

void timer_irq_handler(void)
{
    // A later deadline acknowledges the interrupt.
    prism_timer_arm_after(PRISM_TIMER, TICK_CLOCKS);
    prism_gpio_toggle(PRISM_GPIO_A, 1u);
    ++ticks;
}

int main(void)
{
    prism_uart_puts(PRISM_UART, "Prism drivers\r\n");
    prism_gpio_write(PRISM_GPIO_A, 0);
    prism_gpio_set_outputs(PRISM_GPIO_A, 0xffu);
    prism_gpio_set(PRISM_GPIO_A, 0x80u);

    // 100 MHz / 5000 ticks = 20 kHz; 1250 high ticks = 25% duty.
    prism_pwm_set_timers(PRISM_PWM, 0);
    prism_pwm_configure_timer(PRISM_PWM, 0, 0, 5000u);
    prism_pwm_set_duty(PRISM_PWM, 0, 1250u);
    prism_pwm_update(PRISM_PWM, 1u);
    prism_pwm_set_channels(PRISM_PWM, 1u);
    prism_pwm_set_timers(PRISM_PWM, 1u);

    prism_timer_arm_after(PRISM_TIMER, TICK_CLOCKS);
    csr_set(mie, UINT32_C(1) << IRQ_TIMER);
    csr_set(mstatus, PRISM_MSTATUS_MIE);
    while (ticks < 3u) {
        wfi();
    }
    csr_clear(mie, UINT32_C(1) << IRQ_TIMER);
    prism_timer_disarm(PRISM_TIMER);

    prism_uart_puts(PRISM_UART, "Timer ticks: 3\r\n");
    prism_uart_flush(PRISM_UART);
    for (;;) {
        wfi();
    }
}
```

```sh
make -C local/blink
make sim configs/duo.toml APP=local/blink/.pio/build/prism/firmware.elf EXPECT='Timer ticks: 3'
```

Expect `Prism drivers`, `Timer ticks: 3`, then `PASS: application UART EXPECT matched`.
[Peripheral drivers](#peripheral-drivers) lists every driver and its blocking and
interrupt rules. The same program is `examples/drivers`, a Make project like the
[repository examples](#repository-examples).

### Write the four exercise functions

Four driver functions are left for you to write. Each is an empty stub that
compiles, with a comment above it that gives the registers, their bits and the steps:

| Function | File |
| --- | --- |
| `prism_uart_write_blocking` | `source/soc/peripherals/uart/driver/prism_uart.c` |
| `prism_spi_transfer_byte` | `source/soc/peripherals/spi/driver/prism_spi.c` |
| `prism_i2c_write_reg` | `source/soc/peripherals/i2c/driver/prism_i2c.c` |
| `prism_timer_delay_us` | `source/soc/peripherals/timer/driver/prism_timer.c` |

Run the exercise program before you start:

```sh
make -C examples/driver_exercises SOC=configs/duo.toml
make sim configs/duo.toml APP=examples/driver_exercises/build/program.elf EXPECT='Exercises done'
```

Expect `Timer exercise returned early`, `SPI exercise sent 0xa5, received 0xff`,
`Exercises done` and the `PASS` line. The UART stub sends nothing, so `UART exercise OK` is missing.
Fill in the function bodies, then rerun both commands. The Make build exports the
drivers from these files on every run. Expect `UART exercise OK` first and
`Timer exercise OK`; the SPI line then shows the byte that the simulated MISO input
returns. The I2C check runs only on a SoC that installs the [I2C controller](i2c.md).
Run `make sdk` again to copy your finished drivers into an application's `sdk/target/`.
To return to the stubs, run:

```sh
git restore source/soc/peripherals/uart/driver/prism_uart.c source/soc/peripherals/spi/driver/prism_spi.c source/soc/peripherals/i2c/driver/prism_i2c.c source/soc/peripherals/timer/driver/prism_timer.c
```

## 7. Package a firmware starter

A firmware starter lets someone without a Prism checkout build an application
and upload it to a board programmed with your bitstream. Package it for the SoC
manifest that your bitstream was built from:

```sh
python3 scripts/package_platformio.py --soc configs/duo.toml
```

Expect the paths of `build/platformio-dist/prism-riscv-0.5.0.tar.gz` and
`build/platformio-dist/prism-firmware-starter-0.5.0.zip`. The same directory
holds `SHA256SUMS`:

| File | Contents |
| --- | --- |
| `prism-firmware-starter-0.5.0.zip` | The platform archive and `prism-firmware-example/`, a project for your SoC |
| `prism-riscv-0.5.0.tar.gz` | Prism's PlatformIO platform: build script, uploader, runtime and header generators |
| `SHA256SUMS` | SHA-256 checksums of the two archives |

Give the ZIP to the recipient with your bitstream. The starter's `target/`
directory holds the software target that `make sdk` exports for your SoC
manifest: the ISA, hart count, RAM map, runtime, and the register and interrupt
names of its installed devices. Its `src/main.c` is the program that `make sdk`
writes for that manifest: it blinks bit 0 of the first installed GPIO bank,
under the name your SoC manifest gives that bank, and idles on a SoC without
GPIO. To package your own program instead, add `--starter-project DIR`, where
`DIR` holds `platformio.ini` and `src/main.c`; the starter then carries your
`src/main.c` byte for byte.

The boot service checks each upload's CRC and its
[image header](uart_upload.md#application-image-header): RAM bounds, stack
boundary and entry addresses. The header does not identify the SoC, so a board
programmed from another SoC can accept the upload; the application then fails
where that SoC lacks an instruction or device it uses. Give the recipient the
bitstream built from the SoC manifest you packaged.

The recipient needs PlatformIO Core 6.1+ and
Python 3.11+, unpacks the ZIP, keeps `prism-riscv-0.5.0.tar.gz` beside
`prism-firmware-example/` and builds from `prism-firmware-example/`:

```sh
pio run
```

Expect `.pio/build/prism/firmware.elf`. [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile)
explains which compiler the platform uses. Reset the board into the boot service
as in step 1, then upload:

```sh
pio run -t upload --upload-port /dev/serial/by-id/YOUR_DEVICE
```

Expect `Uploaded and CRC-verified N bytes; application is starting.`, then LED 0
blinking. To run another program, edit `src/main.c` and repeat the upload.
After a hardware change, package a new starter from the changed SoC manifest.

## Runtime requirements

Every hart starts at the same ROM reset vector. The boot service supplies a private
stack and trap vector to each hart. Hart 0 runs the boot service's loader, clears BSS
and enters `main` with interrupts disabled. Secondary harts park: each waits in the
boot service, with machine software interrupts enabled, until another hart raises
its software interrupt ([Run code on both harts](#4-run-code-on-both-harts)).
The SDK entry copies the uploaded `.data` load image into writable RAM before calling `main`.
Upload and restart use this same initialization. Budget RAM for the initialized data's
load and writable copies, BSS, code, constants and each hart's stack reservation.
A returning `main` parks in the boot service. Applications use freestanding C/C++ with
`ilp32` for RV32I or `ilp32e` for RV32E. The SDK derives both ISA and ABI from
the core manifest; in a SoC whose harts use different cores, it uses the ISA and
ABI every hart implements ([Code for one hart's ISA](#code-for-one-harts-isa)). The boot service saves the selected ABI's caller-saved registers in a
64-byte trap frame; the protected stack remains 16-byte aligned for either ABI.
Builds link the toolchain's C library and compiler helpers for the selected ISA and ABI,
which supply the `memcpy` and `memset` calls that GCC makes for large copies and
initializers. Provide system calls for library functions that need them, such as `printf`,
and C++ initialization explicitly.

| Item | Rule |
| --- | --- |
| Stack and diagnostics | 2048 bytes per hart; bottom 16 bytes of the combined reservation hold `last_fault` |
| Image and BSS | Below `RAM_BASE + RAM_BYTES - PRISM_HART_COUNT * stack_bytes`: `0x8000f000` for your two harts, `0x8000f800` for one |
| Image header | First 36 RAM bytes, emitted by the runtime; [layout](uart_upload.md#application-image-header) |
| Retained restart | Clears BSS and restores initialized writable data; a [watchdog reset](watchdog.md#what-a-watchdog-reset-keeps) restarts the application this way |
| UART on entry | Uploaded applications enter with UART at 115200 baud. A retained-image restart preserves an exempt UART's configuration; a reset UART uses its register defaults. |
| ECALL, EBREAK and C.EBREAK | The boot service's trap handler resumes at the next instruction |
| Access faults, misaligned accesses and illegal instructions | The boot service's trap handler stops the hart; `last_fault` holds `mcause`, `mepc`, `mtval` and `mhartid` |
| Register addresses | Include `prism_memory_map.h`; use the matching target |
| ISA helpers | Include `riscv.h`; use instructions implemented by the core |

`last_fault` is shared across harts; quiesce trap writers before reading all of
its fields. With `mie` bit 16 set, a write-back-error interrupt stores the cleared
MWBERR value in `last_fault.mtval` and returns ([memory errors](memory.md#memory-errors)).

## Interrupt callbacks

The boot service's trap handler calls these callbacks for the interrupt causes
enabled in `mie` and ignores other interrupt causes. Define a callback as an
ordinary `void` function with no arguments. The runtime supplies an empty
default for `timer_irq_handler`, `software_irq_handler` and `external_irq_handler`.

| Callback | Called for |
| --- | --- |
| `timer_irq_handler` | Machine timer interrupt |
| `software_irq_handler` | Machine software interrupt; with an interrupt controller, the boot service first clears this hart's MSIP bit |
| `<name>_irq_handler` | A claim from the installed device `<name>`; `prism_irq_handlers.h` declares one for each device whose interrupt routes to the interrupt controller |
| `external_irq_handler` | A claim whose device handler you did not define, and every machine external interrupt on a SoC without an interrupt controller |

For a machine external interrupt, the boot service reads CURRENT_IRQ to claim the
winning source. A zero claim, as when another hart claimed the source first,
returns without a callback. Otherwise the boot service passes the claim ID to
`prism_dispatch_external_irq`, the dispatcher that `make sdk` generates in
`sdk/target/prism_irq_dispatch.c` and builds into your application. The dispatcher
compares the claim ID with each `PRISM_IRQ_<NAME>_CLAIM_ID` and calls that device's
handler. After the callback returns, the boot service runs a fence, so the
callback's device writes complete, and writes the claim ID back to CURRENT_IRQ.
[Interrupts](peripherals.md#interrupts) explains claim IDs and source numbers.

Callbacks run inside the trap handler on the interrupted hart's stack, with
`mstatus.MIE` clear. Each callback follows these rules:

- Clear the device's event before returning; completion releases only the claim,
  so an event left set is claimed again.
- Leave `mstatus.MIE` clear.
- Preserve `mepc` and the `mstatus.MPIE` and `mstatus.MPP` fields; the trap entry
  does not save them, and MRET uses them.
- Do not cause a trap, such as a fault or ECALL: a trap inside a callback replaces `mepc`.

## Multi-hart applications

Hart h's stack top is `RAM_BASE + RAM_BYTES - h * stack_bytes`; `stack_bytes` in
the runtime profile is the per-hart size. The boot service is built into the
bitstream, so rebuild the bitstream and the application together when that size
or the hart count changes.

`prism_wake_hart(h)` sets hart h's MSIP bit in the interrupt controller after a
fence; h must be below `PRISM_HART_COUNT`. On the woken hart, the boot service
clears that MSIP bit and fences before it calls `software_irq_handler`, so the
interrupt level falls before the handler returns. It calls the handler only while
RAM starts with the application header's magic number. Returning parks a secondary hart again. A
wake set during the handler traps again after MRET, and several sets while a bit
is pending run the handler once, so serialize producers when each job needs its
own run. Hart 0 can wake itself after enabling `mie.MSIE` and `mstatus.MIE`.

## Clock rates

Devices count clock cycles, so a delay, baud rate or PWM period depends on the
device's clock. An SDK made from a system manifest has `prism_clocks.h`, which
gives each rate in Hz as the board generates it, rounded down:

| Name | Meaning |
| --- | --- |
| `PRISM_<NAME>_CLOCK_HZ` | Clock that device `<name>` counts, such as `PRISM_TIMER_CLOCK_HZ` |
| `PRISM_HART<n>_CLOCK_HZ` | Hart n's CPU clock |

Compute counts from these names, so that the program keeps its timing on a system with
other clocks: `PRISM_TIMER_CLOCK_HZ / 1000u` timer counts are one millisecond.
A system with several SoCs needs `INSTANCE`, as in
`make sdk <system manifest> INSTANCE=<name> OUTPUT_DIR=<directory>`. `make sim APP=...`
runs peripherals at 100 MHz, or at the highest rate that every installed device
allows, whichever rates the SDK holds.

## Code for one hart's ISA

In a SoC whose slots use different cores, `software-target.json` gives the
profile that every hart implements as `compiler`, and the SDK builds the whole
application, the boot service and the runtime for it. `prism_harts.h`, beside
`prism_memory_map.h`, describes each hart:

| Name | Meaning |
| --- | --- |
| `PRISM_HART<n>_MARCH` | Hart n's compiler ISA string, such as `"rv32imac_zicsr_zifencei"` |
| `PRISM_HART<n>_MISA` | Hart n's `misa` value |
| `PRISM_HART<n>_HAS_<EXT>` | 1 when hart n implements extension `<ext>`, else 0, for each extension any hart implements |
| `prism_hart_misa[n]` | Hart n's `misa` value, indexed by `mhartid` |

`compiler.mk` and the PlatformIO build environment also set `PRISM_HART<n>_MARCH`.
To use instructions that only some harts implement, compile that function for
their ISA with GCC's
[`target` attribute](https://gcc.gnu.org/onlinedocs/gcc/RISC-V-Function-Attributes.html)
and call it only on those harts:

```c
#include <stdint.h>
#include "prism_harts.h"
#include "riscv.h"

#if PRISM_HART0_HAS_M
__attribute__((target("arch=" PRISM_HART0_MARCH)))
static uint32_t scale_native(uint32_t value, uint32_t factor) {
    return value * factor; // MUL on hart 0
}
#endif

static uint32_t scale_common(uint32_t value, uint32_t factor) {
    return value * factor; // the common profile's multiply
}

uint32_t scale(uint32_t value, uint32_t factor) {
#if PRISM_HART0_HAS_M
    if (csr_read(mhartid) == 0) {
        return scale_native(value, factor);
    }
#endif
    return scale_common(value, factor);
}
```

The SDK runs no instruction that a hart lacks: a hart that executes one takes an
illegal-instruction trap, and the boot service stops that hart. Prism does not
emulate missing instructions, including A. The common profile includes A only
when every hart implements it, so share memory through atomics only then.

## Peripheral drivers

Each supplied peripheral's component manifest lists its driver files under
`drivers` ([peripheral component keys](manifests.md#peripheral-components-and-registers)).
The SDK copies the drivers of installed devices only, so a call to a device your
SoC lacks stops at compilation.

| Header | Device | Functions |
| --- | --- | --- |
| `prism_uart.h` | [UART](peripherals.md#uart) | `set_baud`, `putc`, `try_putc`, `puts`, `flush`, `getc`, `try_getc`, `take_errors`, `set_irq_enable`, `write_blocking` |
| `prism_gpio.h` | [GPIO](peripherals.md#gpio) | `set_outputs`, `write`, `set`, `clear`, `toggle`, `read`, `configure_irq`, `take_edges` |
| `prism_timer.h` | [Timer](peripherals.md#timer) | `now`, `set_deadline`, `arm_after`, `disarm`, `delay_us` |
| `prism_irq.h` | [Interrupt controller](peripherals.md#interrupt-controller) | `enable_sources`, `disable_sources`, `set_priority`, `pending`, `enable_cpu` |
| `prism_spi.h` | [SPI](peripherals.md#spi) | `set_divider`, `set_frame_bits`, `hold_cs`, `busy`, `transfer_byte`, `transfer`, `take_events` |
| `prism_i2c.h` | [I2C](i2c.md) | `init`, `command`, `check_idle`, `read_reg`, `write_reg`, `abort`, `recover` |
| `prism_pwm.h` | [PWM](peripherals.md#pwm) | `configure_timer`, `set_duty`, `update`, `set_channels`, `set_polarity`, `set_timers`, `take_wraps` |
| `prism_watchdog.h` | [Watchdog](watchdog.md) | `start`, `stop`, `feed`, `take_reset_cause`, `exempt`, `take_events` |
| `prism_adc.h` | [ADC](adc.md) | `start`, `stop`, `try_read`, `read`, `take_overrun`, `set_irq_enable` |
| `prism_dma.h` | [DMA](dma.md) | `start`, `busy`, `wait`, `stop`, `set_irq_enable`, `channel` |

Each function name is `prism_<device>_<function>`, such as `prism_uart_putc`.
Each header describes its functions, their arguments and the registers they touch.

- Blocking calls, such as `putc`, `getc`, `flush`, `transfer`, `update`, ADC
  `read` and DMA `wait`, poll a status bit with no time limit. I2C calls stop after
  `PRISM_I2C_POLL_LIMIT` polls and return a negative `PRISM_I2C_E*` code.
- `try_` calls return at once with a `bool` that says whether they acted. Call
  them, not blocking calls, from an [interrupt callback](#interrupt-callbacks).
- `take_` calls read a device's event bits, clear exactly those bits and
  return them. Call the device's `take_` function in its `<name>_irq_handler`,
  so the event is clear before the boot service completes the claim.
- `set_irq_enable`, `configure_irq` and `prism_irq_enable_sources` set the
  device and controller enables; `prism_irq_enable_cpu` sets `mie.MEIE` and
  `mstatus.MIE` on the calling hart. [Interrupts](peripherals.md#interrupts) lists the four enables.
- The drivers keep no state in RAM. Give each device one owner at a time:
  an I2C transaction spans several commands from START to STOP, and
  `prism_watchdog_exempt` reads and rewrites an EXEMPT word.

## Repository examples

The directories `examples/gpio_leds`, `pwm`, `drivers`, `driver_exercises` and
`standalone` are Make projects that build without `make sdk`. Pass `SOC` the SoC
manifest your bitstream was built from, so the build uses its ISA, memory map and hart count:

```sh
make -C examples/standalone SOC=configs/duo.toml
make sim configs/duo.toml APP=examples/standalone/build/program.elf EXPECT='Hello from an independent firmware project!'
```

Expect `examples/standalone/build/program.elf`, then
`PASS: application UART EXPECT matched`. To run an example on the board, use its
`upload` target with `SOC` and `PORT`, as `make -C examples/standalone upload SOC=configs/duo.toml PORT=/dev/serial/by-id/YOUR_DEVICE`.
An example that uses a device your SoC lacks stops at compilation with an
undeclared `PRISM_<DEVICE>` name.
`examples/platformio` is a PlatformIO project; its `platformio.ini` shows how
to point it at your SoC manifest.

## Project options

| Option | Meaning |
| --- | --- |
| System or SoC manifest | First argument to `make sdk`; a system manifest also supplies the [clock rates](#clock-rates) |
| `INSTANCE` | SoC instance to target when the system manifest has several |
| `OUTPUT_DIR` | Application directory created by `make sdk` |
| `PORT` | UART device for application Make upload and monitor |
| `CROSS_COMPILE` environment variable | Compiler prefix for applications and the boot service; see [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile) |
| `PIO` | PlatformIO executable for `make sdk` and the application Makefile |
| `upload_speed` in `platformio.ini` | Host upload baud; omit it or set 115200 to match the rate set when Prism builds the boot ROM |
| `monitor_speed` in `platformio.ini` | [Monitor baud](https://docs.platformio.org/en/stable/projectconf/sections/env/options/monitor/monitor_speed.html) for `pio device monitor`; application `make monitor` passes 115200 |

## Troubleshooting

| Symptom | Action |
| --- | --- |
| Upload fails | Look up the message in [UART recovery](uart_upload.md#2-recover-an-upload) |
| GPIO writes produce no light | Check installed GPIO, system pin routes and output enables |
| Stale register definitions or clock rates | Repeat `make sdk` for your system and rebuild the application |
| `prism_clocks.h` is missing | Run `make sdk` with your system manifest; a SoC manifest does not set the board's clocks |
| A device handler never runs | Check the device's IRQ_ENABLE, the controller's ENABLE, `mie.MEIE` and `mstatus.MIE`, and that `prism_irq_handlers.h` declares the handler |
