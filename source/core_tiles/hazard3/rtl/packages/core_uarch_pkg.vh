`ifndef CORE_UARCH_PKG_VH
`define CORE_UARCH_PKG_VH
`include "core_config.vh"

// Parameters passed to the pinned Hazard3 CPU and the derived software ISA.
package core_uarch_pkg;
    // The core manifest supplies one-bit ISA flags. Use signed integer
    // values for the upstream CPU's untyped parameters. An extension that
    // needs another one stays off without it. ISA_MARCH then leaves it out, and
    // make check rejects a core manifest whose isa requests it.
    parameter int EXTENSION_E = (`PRISM_ISA_E) ? 1 : 0; // 16 integer registers
    parameter int EXTENSION_A = (`PRISM_ISA_A) ? 1 : 0; // atomic memory instructions
    parameter int EXTENSION_C = (`PRISM_ISA_C) ? 1 : 0; // 16-bit instruction encodings
    parameter int EXTENSION_M = (`PRISM_ISA_M) ? 1 : 0; // multiply and divide instructions
    // B requests all three constituent bit-manipulation extensions.
    parameter int EXTENSION_ZBA = (`PRISM_ISA_B | `PRISM_ISA_ZBA) ? 1 : 0; // address generation
    parameter int EXTENSION_ZBB = (`PRISM_ISA_B | `PRISM_ISA_ZBB) ? 1 : 0; // basic bit manipulation
    parameter int EXTENSION_ZBS = (`PRISM_ISA_B | `PRISM_ISA_ZBS) ? 1 : 0; // single-bit manipulation
    parameter int EXTENSION_ZBC = (`PRISM_ISA_ZBC) ? 1 : 0; // carry-less multiply
    parameter int EXTENSION_ZBKB = (`PRISM_ISA_ZBKB && EXTENSION_ZBB != 0) ? 1 : 0; // cryptography bit manipulation; needs Zbb
    parameter int EXTENSION_ZBKX = (`PRISM_ISA_ZBKX) ? 1 : 0; // crossbar permutation
    parameter int EXTENSION_ZCB = (`PRISM_ISA_ZCB && EXTENSION_C != 0) ? 1 : 0; // additional compressed instructions; needs C
    parameter int EXTENSION_ZCMP = (`PRISM_ISA_ZCMP && EXTENSION_C != 0) ? 1 : 0; // compressed stack operations; needs C
    parameter int EXTENSION_ZILSD = (`PRISM_ISA_ZILSD) ? 1 : 0; // load/store register pairs
    parameter int EXTENSION_ZCLSD = (`PRISM_ISA_ZCLSD && EXTENSION_ZILSD != 0 && EXTENSION_C != 0) ? 1 : 0; // compressed load/store pairs; needs Zilsd and C
    parameter int EXTENSION_ZIFENCEI = (`PRISM_ISA_ZIFENCEI) ? 1 : 0; // instruction-fetch synchronization

    // Manifest microarchitecture settings select the native custom extensions
    // and user privilege mode independently of the compiler profile.
    parameter int EXTENSION_XH3BEXTM = (`PRISM_CORE_XH3BEXTM) ? 1 : 0; // multi-bit extract instructions
    parameter int EXTENSION_XH3IRQ = (`PRISM_CORE_XH3IRQ) ? 1 : 0; // prioritized external interrupts
    parameter int EXTENSION_XH3PMPM = (`PRISM_CORE_XH3PMPM) ? 1 : 0; // PMP enforcement in M mode without locking
    parameter int EXTENSION_XH3POWER = (`PRISM_CORE_XH3POWER) ? 1 : 0; // custom power-management controls
    parameter int U_MODE = (`PRISM_CORE_U_MODE) ? 1 : 0;
    // Cycles the data port holds a line lock after an exclusive read while
    // the paired exclusive write is awaited.
    parameter int EXCLUSIVE_HOLD_CYCLES = `PRISM_CORE_EXCLUSIVE_HOLD_CYCLES;

    // The package sets the remaining CPU options, including machine CSRs.
    parameter int CSR_M_MANDATORY = 1;
    parameter int CSR_M_TRAP = 1;
    parameter int CSR_COUNTER = 1;
    // M-mode firmware programs NAPOT permissions before entering U mode.
    parameter int PMP_REGIONS = 8;
    parameter int PMP_GRAIN = 3; // 2^(3+2) = 32-byte granule
    parameter int PMP_MATCH_NAPOT = 1;
    parameter int PMP_MATCH_TOR = 0; // A TOR write sets its entry to OFF.
    // Every PMP entry is programmable and resets to zero.
    localparam int PMP_PARAMETER_REGIONS = PMP_REGIONS > 0 ? PMP_REGIONS : 1;
    parameter logic [PMP_PARAMETER_REGIONS-1:0] PMP_HARDWIRED = '0;
    parameter logic [32*PMP_PARAMETER_REGIONS-1:0] PMP_HARDWIRED_ADDR = '0;
    parameter logic [8*PMP_PARAMETER_REGIONS-1:0] PMP_HARDWIRED_CFG = '0;
    // Debug circuitry is selected, with all external debug requests tied
    // inactive at the wrapper. Power acknowledgment is tied high on the shared clk.
    parameter int DEBUG_SUPPORT = 1;
    parameter int BREAKPOINT_TRIGGERS = 4;
    parameter int NUM_IRQS = 52;
    parameter int IRQ_PRIORITY_BITS = 4;
    // All external IRQs bypass the upstream input registers. Supply
    // clk-domain levels; IRQ-to-core combinational paths remain present.
    parameter logic [NUM_IRQS-1:0] IRQ_INPUT_BYPASS = '1;
    // 0x493 = JEDEC bank 10, ID 0x13 (Raspberry Pi), as in RP2350.
    parameter logic [31:0] MVENDORID_VAL = 32'h00000493;
    parameter logic [31:0] MCONFIGPTR_VAL = 32'h0;
    // Full bypassing, unrolled/fast multiply paths and fast branch
    // comparison select the performance-oriented upstream configuration.
    parameter int REDUCED_BYPASS = 0;
    parameter int MULDIV_UNROLL = 2;
    parameter int MUL_FAST = 1;
    parameter int MUL_FASTER = 1;
    parameter int MULH_FAST = 1;
    parameter int FAST_BRANCHCMP = 1;
    parameter int RESET_REGFILE = 1;
    parameter int BRANCH_PREDICTOR = EXTENSION_ZIFENCEI; // FENCE.I clears its entry
    // mtvec bit 1 reads zero, so MODE is direct (0) or vectored (1).
    parameter logic [31:0] MTVEC_WMASK = 32'hfffffffd;

    // MISA.B represents Zba, Zbb and Zbs together; use B in the native
    // profile when all three are implemented so the software description agrees.
    localparam bit EXTENSION_B = (|EXTENSION_ZBA) && (|EXTENSION_ZBB) && (|EXTENSION_ZBS);
    localparam string ISA_MARCH = {
        (|EXTENSION_E) ? "rv32e" : "rv32i", (|EXTENSION_M) ? "m" : "",
        (|EXTENSION_A) ? "a" : "", (|EXTENSION_C) ? "c" : "", EXTENSION_B ? "b" : "",
        "_zicsr", (|EXTENSION_ZIFENCEI) ? "_zifencei" : "",
        !EXTENSION_B && (|EXTENSION_ZBA) ? "_zba" : "",
        !EXTENSION_B && (|EXTENSION_ZBB) ? "_zbb" : "",
        !EXTENSION_B && (|EXTENSION_ZBS) ? "_zbs" : "",
        (|EXTENSION_ZBC) ? "_zbc" : "", (|EXTENSION_ZBKB) ? "_zbkb" : "",
        (|EXTENSION_ZBKX) ? "_zbkx" : "", (|EXTENSION_ZCB) ? "_zcb" : "",
        (|EXTENSION_ZCMP) ? "_zcmp" : "", (|EXTENSION_ZILSD) ? "_zilsd" : "",
        (|EXTENSION_ZCLSD) ? "_zclsd" : ""};
    // Xh3misa supplies the custom extension bitmap even with every optional
    // XH3 extension disabled, so MISA.X is always set.
    localparam string ISA_CUSTOM_EXTENSIONS = {"xh3misa",
        (|EXTENSION_XH3BEXTM) ? " xh3bextm" : "", (|EXTENSION_XH3IRQ) ? " xh3irq" : "",
        (|EXTENSION_XH3PMPM) ? " xh3pmpm" : "", (|EXTENSION_XH3POWER) ? " xh3power" : ""};
    // MISA uses A/B/C/E/I/M/U/X at bits 0/1/2/4/8/12/20/23.
    localparam logic [25:0] ISA_EXTENSIONS =
        ((|EXTENSION_E) ? (26'd1 << 4) : (26'd1 << 8)) |
        (26'(EXTENSION_M != 0) << 12) | (26'(EXTENSION_A != 0) << 0) |
        (26'(EXTENSION_B) << 1) | (26'(EXTENSION_C != 0) << 2) |
        (26'(U_MODE != 0) << 20) | (26'd1 << 23);
endpackage
`endif
