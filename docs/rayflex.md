# Test rays against boxes and triangles with RayFlex

Add the RayFlex accelerator to your [SoC](glossary.md) and test rays against boxes and triangles from C.

## Before you start

- [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile)
- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Register conventions, names and interrupts](peripherals.md#register-conventions-names-and-interrupts)
- [Add a device](configuration.md#add-a-device)
- [Bus masters and cache coherence](memory.md#bus-masters-and-cache-coherence)

## What it does

A ray tracer finds what a ray hits by testing it against many boxes, then against
the triangles inside the boxes it hit. [RayFlex](https://github.com/purdue-aalp/rayflex)
is an open-source datapath from Purdue University that performs both tests in
[binary32](https://en.wikipedia.org/wiki/Single-precision_floating-point_format)
floating point. Prism connects it to the register bus and gives it a bus master port.

For full results, firmware writes one ray into registers and points RayFlex at an array in RAM.
Each array record holds four boxes or one triangle. The accelerator reads a record,
tests it, writes a result record to a second array and continues until COUNT records are
done. Results are written in record order. Like [DMA](dma.md), it reads and writes RAM
coherently with the data caches; follow the [buffer handoff
rules](memory.md#bus-masters-and-cache-coherence) when sharing the arrays.

In this mode, RayFlex reads the next records while it tests and writes earlier ones. Reads and
writes share one bus master port, which carries one beat of 8 bytes at a time, so a run
needs at least 15 beats for each box record and 7 for each triangle. Each beat waits for
the fabric and, in the simulation and the FPGA build below, for a clock crossing.
That wait sets the sustained rate. Between results, the accelerator reads another
beat of input if one is pending. After the last read, it writes queued results
back to back. Even on a long run, the port can sit idle while the last test finishes.

For many rays over the same geometry, set CONTROL.BATCH if you only need to know
which boxes or triangles each ray hits. RayFlex loads up to 256 records once,
reads a list of rays from RAM and writes one [hit mask](#batch-hit-masks) per ray.
It can start one record per RayFlex clock across successive rays if the port
keeps up with ray reads and mask writes. Loading the geometry still takes
12 beats per box record or 5 per triangle. For one ray over fresh records,
the port limits both modes.

RayFlex is written in [Chisel](https://www.chisel-lang.org), a hardware language that
compiles to Verilog. The build does this for you. The first command that uses a SoC
with RayFlex downloads the pinned sources and tools into `build/upstream/`, compiles
them and checks the Verilog against a stored checksum. Later commands reuse the
result until you run `make clean`. The first build needs Git, a network connection
and an x86-64 Linux computer.

## Add it to your SoC manifest

RayFlex connects to the bus master port of either supplied [fabric](glossary.md), under
the same [data cache rule as DMA](dma.md#add-it-to-your-soc-manifest). Append this
block to `configs/duo.toml`:

```toml
[peripherals.rayflex] # Ray-box and ray-triangle accelerator.
component = "../source/soc/peripherals/rayflex/component.toml"
connections = {}
```

The supplied map already reserves the `rayflex` region and interrupt source. Run:

```sh
make check configs/duo.toml
make lint configs/duo.toml
```

Expect `Generating rayflex from https://github.com/purdue-aalp/rayflex` the first time,
then `PASS check: …/configs/duo.toml` and lint finishing without errors.
After hardware edits, follow the [rebuild table](configuration.md#after-a-hardware-change).

### Give it a slower clock

On the Nexys Video, RayFlex's floating-point stages need a clock of at most
33.3 MHz. Add a domain to `[clocks]` in `configs/system.toml` and name it for the
device in `[socs.mcu]`, which leaves the cores and other peripherals at 100 MHz:

```toml
[clocks]
cpu = 100
peripheral = 100
slow = 25 # Clock for RayFlex.

[socs.mcu]
manifest = "duo.toml"
clock = "cpu"
peripheral_clock = "peripheral"
device_clocks = { rayflex = "slow" }
```

```sh
make check configs/system.toml
```

Expect `PASS check: …/configs/system.toml`. Without the `device_clocks` line, the check stops with
`mcu.rayflex: requires a peripheral clock of 1..33333334 Hz`. [Run a device on its
own clock](configuration.md#run-a-device-on-its-own-clock) explains the crossing.

## Registers

Offsets are relative to `PRISM_RAYFLEX_BASE`. The software interface is
`prism_rayflex_registers_v1`.

| Offset | Name | Access | Meaning |
| --- | --- | --- | --- |
| `0x00` | CONTROL | RW | ENABLE[0], TRIANGLE[1] selects triangles, BATCH[2] selects hit masks |
| `0x04` | STATUS | RO/W1C | BUSY[0] RO; DONE[1], READ_ERROR[2], WRITE_ERROR[3], CONFIGURATION_ERROR[4] W1C |
| `0x08` | SOURCE | RW | Address of the first unfinished record or batch ray |
| `0x0c` | DESTINATION | RW | Address of the first unfinished result |
| `0x10` | COUNT | RW | Unfinished records, or unfinished rays in a batch |
| `0x14` | IRQ_ENABLE | RW | COMPLETION[0]: enable the interrupt |
| `0x18` | IRQ_PENDING | RO | COMPLETION[0]: STATUS holds DONE or an error |
| `0x1c` | GEOMETRY | RW | Address of the shared records in a batch |
| `0x20` | RECORDS | RW | Number of shared records, 1 to 256 |
| `0x40`–`0x48` | ORIGIN_X, ORIGIN_Y, ORIGIN_Z | RW | Point where the ray starts |
| `0x4c`–`0x54` | DIRECTION_X, DIRECTION_Y, DIRECTION_Z | RW | Direction of the ray, of any length |
| `0x58`–`0x60` | INVERSE_X, INVERSE_Y, INVERSE_Z | RW | 1 / direction for each component; +infinity for a zero component |
| `0x64` | EXTENT | RW | Largest distance at which a box counts as hit |
| `0x68`–`0x70` | SHEAR_X, SHEAR_Y, SHEAR_Z | RW | Direction ratios for the triangle test |
| `0x74` | AXES | RW | X[1:0], Y[3:2], Z[5:4]: axis numbers, 0 for x to 2 for z |

The registers from ORIGIN_X to SHEAR_Z hold binary32 values. Distances count in
lengths of the direction vector.

Write +infinity to INVERSE for a direction component of either 0 or -0. With
-infinity, which 1 / -0 gives, the ray misses every box. When a direction component is
zero, also keep the origin off the planes of the box faces on that axis: the box test
multiplies zero by infinity there, and can report a miss or too small a distance.

The triangle test looks along the ray, so it needs the axes reordered. AXES.Z is
the axis where the direction has its largest absolute value, and AXES.X and
AXES.Y are the two axes after it in the order x, y, z, x. Swap AXES.X and AXES.Y
when the direction along AXES.Z is negative. SHEAR_X is the direction along AXES.X
divided by the direction along AXES.Z, SHEAR_Y is the same for AXES.Y, and SHEAR_Z
is 1 divided by the direction along AXES.Z. `set_ray` in the [C example](#use-it-from-c)
computes them. The box test ignores SHEAR and AXES, and the triangle test ignores
INVERSE and EXTENT.

### Records and results

Align each array to 8 bytes. Every field is one 32-bit word. Records are read before
earlier results are written, so keep the result array apart from the record array. Each
array must fit in RAM without passing address `0xffffffff`.

Every coordinate of the origin, the direction, the boxes and the triangles must be
finite, and at least one direction component must be nonzero. An infinity or a NaN can
report a hit on a box or triangle that the ray misses.

| Array | Bytes | Words in address order |
| --- | --- | --- |
| Box records | 96 | Minimum x, y, z and maximum x, y, z of box 0, then of boxes 1, 2 and 3 |
| Triangle records | 40 | x, y, z of vertices A, B and C, then one unused word |
| Box results | 24 | Four distances, a flags word, a zero word |
| Triangle results | 16 | Numerator, denominator, hit, a zero word |

A box result lists the boxes from nearest to farthest. Its distances say where the
ray enters each box, zero when it starts inside, and +infinity for a missed box.
In the flags word, bit n is set when entry n is a hit, and bits [2n+9:2n+8] give the
number of the box at entry n.

A triangle result has hit equal to 1 when the ray meets the triangle's front face,
the side from which vertices A, B and C run counterclockwise in right-handed
coordinates. The distance is the numerator divided by the denominator, and
firmware compares it with its own limit. Both words are meaningful only with a hit.

### Batch hit masks

Set GEOMETRY and RECORDS to the address and length of the box or triangle array.
Set SOURCE to an array of rays, COUNT to the number of rays and DESTINATION to
the output array. Keep the three arrays separate. Each ray holds 14 words
(56 bytes) in the same order and format as ORIGIN_X through AXES. RayFlex uses
these words in place of the ray registers. Set BATCH and ENABLE in the same
CONTROL write, adding TRIANGLE for triangles.

Each ray produces a mask in array order, with bit 0 in the low bit of the
first word. A set bit means a hit. For boxes, bit `4 * i + j` names box `j`
of record `i`, before distance sorting. For triangles, bit `i` names triangle
`i`. RayFlex pads each mask with zero bits to a multiple of 8 bytes. Reserve
`(RECORDS + 15) / 16` 64-bit words per ray for boxes or `(RECORDS + 63) / 64`
for triangles, using integer division. Clear BATCH for distances and sorted
box results.

With 256 records, each ray takes 7 read beats and 16 box mask writes or
4 triangle mask writes. These transfers overlap the 256 tests. With fewer
records or longer memory waits, the datapath can run out of rays or wait
for room to write masks.

### Start, stop and errors

For full results, write the ray, SOURCE, DESTINATION and COUNT, then write
CONTROL with ENABLE set and BATCH clear.
In either mode, a start clears DONE and the error flags. An unaligned SOURCE
or DESTINATION sets CONFIGURATION_ERROR and leaves ENABLE clear. A batch also
requires an aligned GEOMETRY and, when COUNT is nonzero, RECORDS from 1 to 256.
A valid start with COUNT zero sets DONE at once. Otherwise RayFlex presents the
first read on its bus master port one RayFlex clock cycle after it accepts the
CONTROL write.

A record in full-result mode or a ray in batch mode finishes when its last
result beat reaches RAM. Each completion advances SOURCE and DESTINATION by
one input and one output and decrements COUNT. When COUNT reaches zero,
ENABLE clears and DONE sets, with every result in RAM. A failed
RAM access sets READ_ERROR or WRITE_ERROR and clears ENABLE; SOURCE, DESTINATION
and COUNT then name the failed record or ray. An error loading GEOMETRY leaves
all rays pending. Every result before a failed record or ray is in RAM and none
after it is written. After WRITE_ERROR, its own result can be partly
written. BUSY clears as a flag sets, so an interrupt handler can start the
next run at once.

While BUSY is set, writes to SOURCE, DESTINATION, COUNT, GEOMETRY, RECORDS and
the ray registers are ignored. A CONTROL write can only clear ENABLE. To stop,
write CONTROL with ENABLE clear. RayFlex finishes each record or ray whose first read has
reached its bus master port by the time it accepts the stop. In full-result
mode, even a stop one RayFlex clock cycle after the start lets the first
record finish. A stop during the geometry load finishes the outstanding beat
and leaves all rays pending.

Poll BUSY until it clears. A stop sets no flag and raises no interrupt unless
the run completes or an access fails. Write ENABLE with the same TRIANGLE
and BATCH settings to continue at the first unfinished record or ray.
Restarting a batch reloads GEOMETRY.

The interrupt output is high while IRQ_ENABLE and IRQ_PENDING are both set. In
`rayflex_irq_handler`, clear the flags through STATUS before returning
([interrupt callbacks](firmware.md#interrupt-callbacks)).

Writes merge enabled bytes. CONTROL, STATUS, IRQ_ENABLE and AXES need byte 0
enabled. An access with no enabled bytes, spanning two words or outside the
register table completes with a bus error and has no register effect. RayFlex
resets with the fabric, which clears every register, so a [watchdog](watchdog.md)
needs no `[exempt]` entry for it.

## Use it from C

Create or refresh your application with the addresses and register fields from your SoC manifest:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`. Replace
`local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_memory_map.h"

struct box {
    float min[3];
    float max[3];
};

struct triangle {
    float vertex[3][3];
    float unused; // pads the record to 40 bytes
};

struct ray {
    float origin[3];
    float direction[3];
    float inverse[3];
    float extent;
    float shear[3];
    uint32_t axes;
};

struct box_result {
    float distance[4]; // nearest first
    uint32_t flags; // hit bits 3:0, box numbers 15:8
    uint32_t zero;
};

struct triangle_result {
    float numerator;
    float denominator;
    uint32_t hit;
    uint32_t zero;
};

static struct box boxes[4] __attribute__((aligned(8))) = {
    {{-1, -1, 4}, {1, 1, 6}},
    {{-1, -1, 1}, {1, 1, 2}},
    {{5, 5, 1}, {6, 6, 2}}, // beside the ray
    {{-1, -1, 8}, {1, 1, 9}},
};
static struct triangle triangles[1] __attribute__((aligned(8))) = {
    {{{-1, -1, 5}, {-1, 3, 5}, {3, -1, 5}}, 0},
};
static volatile struct box_result box_results[1] __attribute__((aligned(8)));
static volatile struct triangle_result triangle_results[1] __attribute__((aligned(8)));

static struct ray rays[2] __attribute__((aligned(8)));
static volatile uint64_t masks[2];

static uint32_t bits(float value)
{
    union {
        float value;
        uint32_t bits;
    } word = {value};
    return word.bits;
}

// Compute the values that RayFlex needs from the direction. INVERSE is
// +infinity for a component of either 0 or -0: both equal 0 in the comparison, which
// selects +0 for the division.
static void set_ray(struct ray *ray, const float origin[3], const float direction[3], float extent)
{
    float size[3];
    uint32_t x;
    uint32_t y;
    uint32_t z = 0;

    for (uint32_t i = 0; i < 3u; i++) {
        float component = direction[i] == 0 ? 0 : direction[i];

        ray->origin[i] = origin[i];
        ray->direction[i] = component;
        ray->inverse[i] = 1.0f / component;
        size[i] = direction[i] < 0 ? -direction[i] : direction[i];
        if (size[i] > size[z]) {
            z = i;
        }
    }
    x = (z + 1u) % 3u;
    y = (z + 2u) % 3u;
    if (direction[z] < 0) { // keep the winding of the triangles
        uint32_t swap = x;
        x = y;
        y = swap;
    }
    ray->extent = extent;
    ray->shear[0] = direction[x] / direction[z];
    ray->shear[1] = direction[y] / direction[z];
    ray->shear[2] = 1.0f / direction[z];
    ray->axes = (x << PRISM_RAYFLEX_AXES_X_SHIFT) | (y << PRISM_RAYFLEX_AXES_Y_SHIFT) |
        (z << PRISM_RAYFLEX_AXES_Z_SHIFT);
}

static void load_ray(const struct ray *ray)
{
    PRISM_RAYFLEX->origin_x = bits(ray->origin[0]);
    PRISM_RAYFLEX->origin_y = bits(ray->origin[1]);
    PRISM_RAYFLEX->origin_z = bits(ray->origin[2]);
    PRISM_RAYFLEX->direction_x = bits(ray->direction[0]);
    PRISM_RAYFLEX->direction_y = bits(ray->direction[1]);
    PRISM_RAYFLEX->direction_z = bits(ray->direction[2]);
    PRISM_RAYFLEX->inverse_x = bits(ray->inverse[0]);
    PRISM_RAYFLEX->inverse_y = bits(ray->inverse[1]);
    PRISM_RAYFLEX->inverse_z = bits(ray->inverse[2]);
    PRISM_RAYFLEX->extent = bits(ray->extent);
    PRISM_RAYFLEX->shear_x = bits(ray->shear[0]);
    PRISM_RAYFLEX->shear_y = bits(ray->shear[1]);
    PRISM_RAYFLEX->shear_z = bits(ray->shear[2]);
    PRISM_RAYFLEX->axes = ray->axes;
}

// Test count records or rays and return nonzero when every result is in RAM.
static int trace(const void *source, volatile void *destination, uint32_t count, uint32_t operation)
{
    uint32_t status;

    PRISM_RAYFLEX->source = (uint32_t)(uintptr_t)source;
    PRISM_RAYFLEX->destination = (uint32_t)(uintptr_t)destination;
    PRISM_RAYFLEX->count = count;
    PRISM_RAYFLEX->control = operation | PRISM_RAYFLEX_CONTROL_ENABLE_MASK;
    do {
        status = PRISM_RAYFLEX->status;
    } while (status & PRISM_RAYFLEX_STATUS_BUSY_MASK);
    PRISM_RAYFLEX->status = status;
    return status == PRISM_RAYFLEX_STATUS_DONE_MASK;
}

int main(void)
{
    static const float origin[3] = {0, 0, 0};
    static const float second_origin[3] = {5.5f, 5.5f, 0};
    static const float direction[3] = {0, 0, 1};
    const char *message = "RAYFLEX_PASS\n";
    int passed;

    set_ray(&rays[0], origin, direction, 100);
    set_ray(&rays[1], second_origin, direction, 100);
    load_ray(&rays[0]);
    passed = trace(boxes, box_results, 1, 0);
    // Box 1 is nearest, then boxes 0 and 3. The missed box 2 comes last.
    passed = passed && box_results[0].flags == (0x7u | (1u << 8) | (0u << 10) | (3u << 12) | (2u << 14));
    passed = passed && box_results[0].distance[0] == 1 && box_results[0].distance[1] == 4 &&
        box_results[0].distance[2] == 8;

    passed = passed && trace(triangles, triangle_results, 1, PRISM_RAYFLEX_CONTROL_TRIANGLE_MASK);
    passed = passed && triangle_results[0].hit &&
        triangle_results[0].numerator / triangle_results[0].denominator == 5;

    PRISM_RAYFLEX->geometry = (uint32_t)(uintptr_t)boxes;
    PRISM_RAYFLEX->records = 1;
    passed = passed && trace(rays, masks, 2, PRISM_RAYFLEX_CONTROL_BATCH_MASK);
    passed = passed && masks[0] == 0xbu && masks[1] == 0x4u;

    PRISM_RAYFLEX->geometry = (uint32_t)(uintptr_t)triangles;
    passed = passed && trace(rays, masks, 2,
        PRISM_RAYFLEX_CONTROL_BATCH_MASK | PRISM_RAYFLEX_CONTROL_TRIANGLE_MASK);
    passed = passed && masks[0] == 1 && masks[1] == 0;

    if (!passed) {
        message = "RAYFLEX_FAIL\n";
    }
    while (*message) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = (uint8_t)*message++;
    }
    while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    return !passed;
}
```

The first ray starts at the origin and points along z. It enters box 1 at distance 1,
box 0 at 4 and box 3 at 8, passes beside box 2 and meets the triangle at 5.
In the batch, its box mask has bits 0, 1 and 3 set. The second ray starts
at (5.5, 5.5, 0), hits only box 2 and misses the triangle.

Supplied cores calculate `float` values in software, so `set_ray` costs more CPU time
than starting a run; test many records with each ray.

Build and run the application:

```sh
make -C local/blink
make sim configs/duo.toml APP=local/blink/.pio/build/prism/firmware.elf EXPECT=RAYFLEX_PASS
```

Expect `firmware.elf` and `firmware.bin` in `local/blink/.pio/build/prism`, then
`PASS: application UART EXPECT matched`.

## Connect it to board pins

RayFlex has no board pins. With the [slower clock](#give-it-a-slower-clock) in your
system manifest, rebuild and program the FPGA, then upload the application, replacing
`YOUR_DEVICE` with J13's port
([Upload an application](uart_upload.md#1-upload-an-application)):

```sh
make check configs/system.toml
make bitstream configs/system.toml
make program configs/system.toml
make upload configs/system.toml APP=local/blink/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Press CPU_RESETN before the upload command. Expect `PASS check: …/configs/system.toml`,
a bitstream that meets timing and the `PROGRAMMED:` line, then
`Uploaded and CRC-verified N bytes; application is starting.` and `RAYFLEX_PASS`.
Press Ctrl-C to close the monitor.

RayFlex and the [HardFloat](https://github.com/ucb-bar/berkeley-hardfloat) library inside
it each have a BSD 3-Clause licence. If you give someone else the bitstream or the
generated Verilog, include both notices. The build keeps them in
`build/upstream/rayflex-<hash>/notices/`.

## Test it

```sh
make sim source/soc/peripherals/rayflex/component.toml
```

Expect `PASS rayflex_tb`, followed by a `PASS sim` line. The bench compares random boxes and triangles
with a reference model and checks the registers, errors, stop, restart and reset. It also
checks that the first read follows the start without a gap, that requests continue
through slow writes and that queued results are written back to back after the last read.
The batch case compares every mask bit with the full results and checks for
one issue per RayFlex clock across eight rays over 256 records with one
or ten clocks per beat. In `rayflex_tb.log` under the printed output directory,
`busy_clocks` includes geometry loading and the last write. Divide `tests` by
`busy_clocks` for the whole-run rate, or by `issue_clocks` for the rate from
the first through the last issue.
With [`GENERATE=0`](build-system.md#environment) and no earlier build of RayFlex, the command prints
`SKIP rayflex_tb` instead.
