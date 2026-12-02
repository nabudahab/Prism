`ifndef CORE_UARCH_PKG_VH
`define CORE_UARCH_PKG_VH

// Parameters passed to the pinned Hazard3 CPU and the derived software ISA.
package core_uarch_pkg;
    // RV32 I/M/A/C, machine CSRs/counters, U mode, the selected Zb/Zc
    // extensions and Hazard3 bit/IRQ/PMP/power extensions below.
    parameter int EXTENSION_A = 1;
    parameter int EXTENSION_C = 1;
    parameter int EXTENSION_M = 1;
    parameter int EXTENSION_ZBA = 1;
    parameter int EXTENSION_ZBB = 1;
    parameter int EXTENSION_ZBC = 0;
    parameter int EXTENSION_ZBS = 1;
    parameter int EXTENSION_ZCB = 1;
    parameter int EXTENSION_ZCMP = 1;
    parameter int EXTENSION_ZBKB = 1;
    parameter int EXTENSION_ZIFENCEI = 1;
    parameter int EXTENSION_XH3BEXTM = 1;
    parameter int EXTENSION_XH3IRQ = 1;
    parameter int EXTENSION_XH3PMPM = 1;
    parameter int EXTENSION_XH3POWER = 1;
    parameter int CSR_M_MANDATORY = 1;
    parameter int CSR_M_TRAP = 1;
    parameter int CSR_COUNTER = 1;
    parameter int U_MODE = 1;
    // M-mode firmware programs NAPOT permissions before entering U mode.
    parameter int PMP_REGIONS = 8;
    parameter int PMP_GRAIN = 3; // 2^(3+2) = 32-byte granule
    parameter int PMP_MATCH_NAPOT = 1;
    parameter int PMP_MATCH_TOR = 0; // A TOR write sets its entry to OFF.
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
    parameter int BRANCH_PREDICTOR = 1;
    // mtvec bit 1 reads zero, so MODE is direct (0) or vectored (1).
    parameter logic [31:0] MTVEC_WMASK = 32'hfffffffd;

    localparam string ISA_MARCH = {"rv32i", EXTENSION_M ? "m" : "",
        EXTENSION_A ? "a" : "", EXTENSION_C ? "c" : "",
        CSR_M_MANDATORY ? "_zicsr" : "", EXTENSION_ZIFENCEI ? "_zifencei" : "",
        EXTENSION_ZBA ? "_zba" : "", EXTENSION_ZBB ? "_zbb" : "",
        EXTENSION_ZBC ? "_zbc" : "", EXTENSION_ZBKB ? "_zbkb" : "",
        EXTENSION_ZBS ? "_zbs" : "", EXTENSION_ZCB ? "_zcb" : "",
        EXTENSION_ZCMP ? "_zcmp" : ""};
    localparam string ISA_CUSTOM_EXTENSIONS = {
        EXTENSION_XH3BEXTM ? "xh3bextm " : "", EXTENSION_XH3IRQ ? "xh3irq " : "",
        EXTENSION_XH3PMPM ? "xh3pmpm " : "", EXTENSION_XH3POWER ? "xh3power" : ""};
    localparam logic [25:0] ISA_EXTENSIONS = (26'd1 << 8) |
        (26'(EXTENSION_M != 0) << 12) | (26'(EXTENSION_A != 0) << 0) |
        (26'(EXTENSION_C != 0) << 2) | (26'(U_MODE != 0) << 20) |
        (26'((EXTENSION_XH3BEXTM | EXTENSION_XH3IRQ | EXTENSION_XH3PMPM | EXTENSION_XH3POWER) != 0) << 23);
endpackage
`endif
