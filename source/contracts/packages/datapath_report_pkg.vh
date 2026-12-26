`ifndef DATAPATH_REPORT_PKG_VH
`define DATAPATH_REPORT_PKG_VH

// Selects the reporters that exist only to publish records. A build that
// defines SYNTHESIS omits them unless it defines this macro itself.
`ifndef SYNTHESIS
`define PRISM_RETIREMENT_RECORDS
`endif

// Retirement record carried by datapath_report_if.vh; the interface sizes
// each publication batch independently of the producing core.
package datapath_report_pkg;

    // One record per retirement (including MRET) or trap entry. Start each
    // record from '0 so absent effects compare equal across producers.
    typedef struct packed {
        // One publication event; invalid lanes are skipped by the serializer.
        logic valid;
        // Contiguous per-hart sequence from zero, independent of CPU cycles.
        logic [63:0] order;
        // Original instruction PC/encoding and resolved next architectural PC.
        // A 16-bit encoding occupies bits 15:0 with bits 31:16 zero.
        logic [31:0] pc;
        logic [31:0] instruction;
        logic [31:0] pc_after;
        // A trap entry reports the written mepc, the faulting instruction and
        // the handler PC. Use encoding zero for interrupts and fetch faults
        // without an instruction. Cause is the written mcause; every
        // effect below is zero. The excepting instruction does not retire.
        logic trap;
        logic [31:0] cause;
        // Operand values that the instruction at pc used from the registers its
        // rs1 and rs2 fields name, also on a trap entry with an instruction. A
        // 16-bit instruction has the operands of the 32-bit one it expands to:
        // C.MV reads its source as rs2, and C.BEQZ compares rs1.
        // Unspecified for an operand the instruction does not read; zero from a
        // producer that does not report operands.
        logic [31:0] rs1_value;
        logic [31:0] rs2_value;
        // Only nonzero GPR destinations count; zero all three fields otherwise.
        logic rd_write;
        logic [4:0] rd;
        logic [31:0] rd_value;
        // The instruction's memory operation completed, possibly in a cache.
        // This does not imply a dirty store is already visible in backing RAM.
        logic memory_completed;
        // Original byte address, not the aligned bus-beat address.
        logic [31:0] memory_address;
        // Masks/value bytes are positioned within address & ~3, not a 64-bit
        // fabric beat. Zero bytes outside each mask. A signed load's rd_value
        // can differ from its raw masked read_value. Failed SC has completed=1
        // and its attempted address, but no read/write masks or memory values.
        logic [3:0] read_mask;
        logic [3:0] write_mask;
        logic [31:0] read_value;
        logic [31:0] write_value;
        // Terminal simulation marker on the final retirement record; no
        // architecturally visible effect follows it.
        // With +FINISH_ON_WFI, surviving WFI at mie==0 has pc_after=pc+4.
        // Stop publishing until reset. Cache cleanup completes separately.
        logic halt;
    } retirement_t;
endpackage
`endif // DATAPATH_REPORT_PKG_VH
