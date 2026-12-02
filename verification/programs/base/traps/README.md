# Base end-to-end trap assembly tests

Run Base firmware that triggers exceptions and checks the saved trap state and return address.

## Before you start

- [Tool installation](../../../../docs/getting-started.md#2-install-the-tools)
- [Base ISA configuration](../../../../docs/configuration.md#1-choose-isa-extensions)

## Run the trap suite

The trap records need one Base hart, so run them on `configs/base.toml`. Run from
the repository root:

```sh
make sim configs/base.toml
```

The SoC suite runs each applicable program as two cases, at RAM latencies of one and seven clocks.
A successful case prints `PASS system_tb case=trap_<program>_lat<latency>`.

Most cases start in a short ROM trampoline that jumps to the raw RAM image at
`RAM_BASE`. The program installs its own machine-mode trap handler. The
`c_handler` cases start the resident boot service in restart mode and enter a RAM
application through its header. They use the ROM's normal trap entry and C
handler. The bench observes trap entry and MRET and rejects requests on the
external MMIO bus.

| Program | Expected traps | Checks |
| --- | ---: | --- |
| `ecall.asm` | 1 | M-mode ECALL (11), zero mtval, preserved arguments, younger store squash |
| `ebreak.asm` | 1 | Breakpoint (3), zero mtval, return and younger store squash |
| `illegal_instruction.asm` | 3, or 6 without A | Illegal instruction (2): zero and reserved shift/load encodings, plus AMOADD.W, LR.W and SC.W without A; mtval equals instruction |
| `instruction_misaligned.asm` | 3 | Taken BEQ, JAL, JALR (0); fault belongs to branch/jump; link register unchanged; JALR bit-zero masking |
| `instruction_access_fault.asm` | 2 | Fetches at the UART base and an aligned unmapped address trap with cause 1 and record the target PC |
| `load_misaligned.asm` | 3, or 4 without A | LW, LH, LHU address faults (4); without A, the LR.W decode fault (2) precedes alignment; destination unchanged |
| `store_misaligned.asm` | 2, or 3 without A | SW, SH address faults (6); without A, the SC.W decode fault (2) precedes alignment; memory/destination unchanged |
| `nonfaulting.asm` | 0 | Not-taken misaligned branch, byte accesses, aligned halfword/word accesses, JALR target+1 |
| `c_handler.asm` | 2 | ECALL preserves a0, a1 and a7. ECALL and EBREAK record their fault details and return to the next instruction. |

The raw-image handler in `trap_test.inc` checks mcause, mepc, mtval and the
MIE/MPIE status transition. It writes the recovery PC to mepc immediately
before MRET, so the return must use that address. It can resume after faults
that the resident C handler treats as fatal.

`illegal_instruction`, `load_misaligned` and `store_misaligned` add their LR, SC
and AMO checks when GCC leaves `__riscv_atomic` undefined, that is, when the SoC's
ISA omits A; [rv32a.S](../../rv32a.S) checks those instructions on a core with A.
The instruction-misalignment cases require C to be disabled, because with C every
even target is legal.

Instruction-misalignment cases use exact `.word` encodings: GNU assembler can
expand a symbolic conditional branch to an inverted branch plus JAL, changing
the identity of the instruction that faults. The raw test images use four-byte
instructions.

Each program writes a signature, clears `mie` with `csrwi mie, 0` and executes
`wfi`. Each record passes `+FINISH_ON_WFI`; the bench waits for the D-cache
flush before checking physical RAM. Every signature starts with success magic
`0x54524150`, expected trap count on success and failure code. Raw-image
signatures also record the last cause, last mepc, last mtval and a
younger-store poison word. Failure codes: 1=cause, 2=mepc, 3=mtval, 4=status,
5=unexpected trap, 6=count/missing trap, 7=register preservation, 8=younger store,
9=argument preservation, 10=faulting store changed memory, 11=hart ID.

Each case writes its images, logs and trap/MRET trace (`traps.csv`) in its
output directory. On an MRET row, `pc` gives the return instruction's address
and `target` gives the resume address. The raw test startup loads `__stack_top`,
which the linker places at the end of installed RAM. The raw-image build also
defines `_stack_top` and `__stack_end` as aliases for that address.

## Run one case

Run the ECALL case at RAM latency 7:

```sh
make sim configs/base.toml CASE=trap_ecall_lat7
```

Expect `PASS system_tb case=trap_ecall_lat7`.

Run the same ECALL fixture from RAM and compare its records with Spike:

```sh
make sim configs/base.toml BENCH=system_tb CASE=trap_stream/ecall
```

Expect `PASS system_tb case=trap_stream/ecall`. The RAM-start breakpoint
fixture checks the trap record while allowing either legal `mtval` value.
See the [case lookup](../../../../docs/test-catalog.md#soc-cases) for the
other RAM-start trap records.

To test the resident C handler, run `CASE=trap_c_handler_lat7` instead. Expect
`PASS system_tb case=trap_c_handler_lat7`. Keep your SoC's boot service enabled
for this case. The bench preloads the application and restarts it from RAM.
The [system case table](../../../../testbench/soc/system_tb.toml) holds each
record's images, plusargs and conditions.
