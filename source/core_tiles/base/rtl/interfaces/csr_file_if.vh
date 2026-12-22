`ifndef CSR_FILE_IF_VH
`define CSR_FILE_IF_VH
`include "datapath_packets_pkg.vh"

// Machine CSR storage port (csr_file.sv). The datapath drives read_request,
// write_request, trap_enter/mret with the trap payload, events, retired, irq_pending
// and the write-back error inputs; CSR storage drives read_response, the
// *_value state and interrupt_pending.
//
// Reads are combinational; a disabled read, or an address the read
// multiplexer does not decode, returns zero. A matching software write overlays
// the read before its commit edge. Software writes and hardware events use rising
// clk edges: hold each payload through that edge and enable each event only for
// the edge it applies to. There is no request queue or acknowledgement. On one
// edge, trap entry overwrites software mepc/mcause/mtval writes, and MSTATUS
// composes the software write, then trap entry, then MRET; raise trap_enter
// and mret together only when that composition is intended. A counter write
// replaces that edge's increment. The caller retires MRET as an ordinary WB
// instruction and issues at most one retirement event. irq_pending is sampled
// whatever the enables; software writes cannot clear the sources. CSR legality
// (csr_implemented) belongs to the caller.
//
// writeback_error is high for one cycle per lost D-cache line. Hold
// writeback_error_hold from an MWBERR writer's read-capture edge through its
// commit edge. An older fence must be able to record its losses before that
// snapshot. Records arriving during the hold wait until it drops.
// Hold mcycle_hold over the same edges of an instruction that sets or clears
// bits of MCYCLE or MCYCLEH. MCYCLE pauses, so the half that the instruction
// writes still belongs to the other one.
// Asynchronous active-low n_rst clears stored state except the fixed
// MSTATUS.MPP.
interface csr_file_if;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;

    csr_read_request_t read_request;
    word_t read_response;
    csr_write_t write_request;

    // Hardware-event inputs, sampled by CSR storage on the rising edge.
    logic trap_enter;
    logic mret;
    word_t trap_pc;
    word_t trap_cause;
    word_t trap_value;
    // Independent rising-edge events. A held request counts once per waiting edge.
    performance_events_t events;
    logic retired; // One surviving WB instruction commits at this edge.
    word_t irq_pending; // Pending interrupts in the mip bit layout
    logic writeback_error; // A D-cache line was lost; one cycle per line
    word_t writeback_error_line; // That line's byte address
    logic writeback_error_hold; // Defer records through the writer's commit
    logic mcycle_hold; // Pause MCYCLE through a set or clear's commit

    // State exposed directly to pipeline trap/return and interrupt logic.
    word_t mepc_value;
    word_t mtvec_value;
    word_t mstatus_value;
    word_t mie_value;
    word_t mip_value;
    // CSR storage drives this rising-edge summary of committed state:
    // MSTATUS.MIE && |(MIE & MIP & MIE_MACHINE_MASK), covering WBEIP/MEIP/MSIP/MTIP.
    // It includes that edge's writes, sampled IRQ levels, MWBERR.VALID alias and
    // trap/MRET updates, stays stable between rising edges, and clears with
    // asynchronous n_rst. Consumers may use it at the following rising edge;
    // it does not encode source priority or WFI's globally masked wake condition.
    logic interrupt_pending;

    modport rf (
        input   read_request, write_request, trap_enter, mret, events,
                trap_pc, trap_cause, trap_value, retired, irq_pending,
                writeback_error, writeback_error_line, writeback_error_hold, mcycle_hold,
        output  read_response, mepc_value, mtvec_value, mstatus_value, mie_value, mip_value, interrupt_pending
    );
    modport tb (
        input   read_response, mepc_value, mtvec_value, mstatus_value, mie_value, mip_value, interrupt_pending,
        output  read_request, write_request, trap_enter, mret, events,
                trap_pc, trap_cause, trap_value, retired, irq_pending,
                writeback_error, writeback_error_line, writeback_error_hold, mcycle_hold
    );
endinterface

`endif //CSR_FILE_IF_VH
