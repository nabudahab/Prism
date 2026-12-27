# Use SERV

You will install the pinned SERV source, run it as the one tile of `configs/base.toml`, choose its datapath width and simulate an application on it.

## Before you start

- [Tools](getting-started.md#2-install-the-tools), including PlatformIO for step 4
- [Spike](verification.md#set-up-spike), for the program comparisons in step 2
- [The one-tile SoC manifest, `configs/base.toml`](../configs/base.toml)
- [SERV documentation](https://serv.readthedocs.io/en/latest/)

## 1. Install the pinned source

[SERV](https://github.com/olofk/serv/tree/f200eb2ed7b69ac1c6b8eddd47654522aeee5ce8) is a bit-serial RV32I CPU: it processes one bit of each
operand per clock to keep the core small. QERV is the same CPU with a 4-bit
datapath. Prism builds both, unmodified, from one
[Git submodule](https://git-scm.com/docs/git-submodule). SERV's RTL is distributed under the
[ISC licence](https://github.com/olofk/serv/blob/f200eb2ed7b69ac1c6b8eddd47654522aeee5ce8/LICENSE).
Run:

```sh
git submodule update --init source/core_tiles/serv/upstream
```

Expect step 2's `make check` to pass. While the source is missing, Prism stops
with `initialize the submodule with` and a `git submodule update --init` command
for that path.

## 2. Test the connection

Replace the `[[tiles]]` block of `configs/base.toml` with:

```toml
[[tiles]]
core = "../source/core_tiles/serv/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

This tile uses [uncached transports](glossary.md) for both channels. SERV holds
each request until it completes, so its tile uses their
[direct connection](interfaces.md#direct-connection), which stores no waiting request. Run:

```sh
make check configs/base.toml
make lint configs/base.toml
make sim source/core_tiles/serv/core.toml
```

Expect `PASS check:` with the path of `configs/base.toml`, then lint output with
no `%Warning` or `%Error` lines. The component suite prints
`PASS core_tile_tb case=directed`, one `PASS core_tile_tb` line for each program
compared with Spike and a final `PASS sim` line with the path of
`source/core_tiles/serv/core.toml`.

SERV tiles also share memory with other harts in a [tile array](glossary.md),
beside SERV or other supplied cores.
[Change the tile count or fabric](configuration.md#3-change-the-tile-count-or-fabric)
mixes cores.

## 3. Choose the datapath width

In `source/core_tiles/serv/core.toml`, change the `[microarchitecture]` line to:

```toml
DATAPATH_BITS = 4
```

`DATAPATH_BITS = 1` builds SERV, and `4` builds QERV. QERV spends 8 clocks on each pass
over a 32-bit operand where SERV spends 32, and uses more logic. Both run the same
software. Run:

```sh
make sim source/core_tiles/serv/core.toml
```

Expect the same `PASS` lines as in step 2. To choose the width for one SoC, set
`core_settings = { DATAPATH_BITS = 4 }` in its `[[tiles]]` block instead. Return to the supplied width when you finish:

```sh
git restore source/core_tiles/serv/core.toml
```

## 4. Simulate an application

Keep SERV selected in `configs/base.toml`, then create an application for this SoC
in `local/serv-app`:

```sh
make sdk configs/base.toml OUTPUT_DIR=local/serv-app
```

Expect `SDK:`, the application path and `(serv, rv32i_zicsr_zifencei)`. Replace
`local/serv-app/main.c` with the greeting program from
[Simulate an application](firmware.md#2-simulate-an-application), then run:

```sh
make -C local/serv-app
make sim configs/base.toml APP=local/serv-app/.pio/build/prism/firmware.elf EXPECT='Hello from Prism!'
```

Expect `Hello from Prism!` from the simulated UART. Return `configs/base.toml` to its Base tile:

```sh
git restore configs/base.toml
```

## CPU reference

The tile implements RV32I with Zicsr and Zifencei in machine mode. SERV executes
the RV32I instructions, jumps, traps and MRET. Prism's
[`serv_hart.sv`](../source/core_tiles/serv/rtl/serv_hart.sv) decodes each fetched
instruction first and supplies the rest of the machine-mode behavior,
`DATAPATH_BITS` bits per clock where SERV works that way:

- Unknown encodings, unknown CSR addresses and writes to read-only CSRs raise an
  illegal-instruction trap.
- A failed fetch, load or store raises its access fault with the failed
  instruction's address in `mepc`. A failed load leaves rd unchanged.
- Software, timer and external interrupts each have their own `mie` and `mip` bits.
  Interrupt priority is lost write-back, external, software, then timer.
- `mtvec` is direct: its MODE field reads zero, and every trap enters at BASE.
- An interrupt is taken between two instructions, before the next one is fetched. A fetch that
  has started completes first, and so does its instruction.
- WFI waits for a locally enabled interrupt, independently of global MIE.
- FENCE waits for the data cache to clean. FENCE.I also invalidates the instruction cache.
- An ordinary instruction takes one clock more than on SERV alone with the same memory,
  because a register holds the fetched instruction while Prism decodes it. With a data
  cache, a load or store takes one more, for the [probe](../source/contracts/interfaces/dcache_if.vh)
  that precedes each access. An instruction that accesses a counter or `mcountinhibit` also
  waits for the counter's next step. FENCE and FENCE.I make two passes, as a load does, and
  wait for the caches.
- `mcycle` advances in steps of 64 / `DATAPATH_BITS` clocks. Because every access to it or
  to `mcountinhibit` falls on a step, a difference between two reads is the exact number of
  clocks between them with CY clear. With IR clear, `minstret` counts each retired
  instruction except one that writes `minstret` or `minstreth`.
- `MWBERR` records [lost write-backs](memory.md#memory-errors).
- The integer registers, `mtvec`, `mscratch`, `mepc` and `mtval` share one RAM
  and keep their values across reset.
- For a 100 MHz tile clock on the Nexys Video, keep the default
  [`GOAL=fmax`](build-system.md#synthesis-goal-and-effort). `GOAL=area` makes the tile
  smaller and misses that clock.
- With `DATAPATH_BITS = 1`, clock hart 0's tile at 16 MHz or more. The boot service on a
  slower one falls behind the [serial upload](uart_upload.md#serial-settings).
