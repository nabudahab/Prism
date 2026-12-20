`ifndef CSR_FILE_SV
`define CSR_FILE_SV
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"

// Machine CSR storage with Base's CSR set, reset values and WARL rules
// (csr_implemented and csr_apply_write in core_uarch_pkg.vh). Reads are
// combinational from the stored state. The software write, trap entry, MRET,
// the counters and the write-back error record update together on the rising
// clk edge; asynchronous active-low n_rst clears the state, with mstatus.MPP
// fixed to machine mode. HART_ID is mhartid.
// The caller checks legality: read_address and write_address name
// implemented addresses, and a write never names a read-only one.
// Same-edge updates apply in program order: the software write, then trap
// entry, then MRET. An mcycle write replaces that edge's increment; a minstret
// write replaces the writer's own increment and follows the increments of the
// read_retired_before older instructions.
// MWBERR (0x7c0) records D-cache write-back failures: [31:2] LINE, the first
// lost line's address; [1] OVERFLOW, another line was lost while VALID was
// set; [0] VALID, which is mip bit 16. Software can only clear VALID/OVERFLOW,
// and a record on the edge of that write is applied after it.
module csr_file #(
    parameter logic [31:0] HART_ID = 32'd0
) (
    input  logic clk,
    input  logic n_rst,

    input  riscv_pkg::csridx_t read_address,
    // Instructions that retire in this cycle ahead of the CSR instruction:
    // its minstret read, and the value its minstret write starts from,
    // include them.
    input  logic [$clog2(core_uarch_pkg::COMMIT_LIMIT+1)-1:0] read_retired_before,
    output riscv_pkg::word_t read_value,

    input  logic write_enable,
    input  riscv_pkg::csridx_t write_address,
    // CSR_WRITE replaces the CSR with write_operand; CSR_SET and CSR_CLEAR act
    // on the value read, so read_address names the same CSR. The WARL rules
    // apply to the result.
    input  core_uarch_pkg::csr_op_t write_op,
    input  riscv_pkg::word_t write_operand,

    input  logic trap_enter,
    input  riscv_pkg::word_t trap_pc,
    input  riscv_pkg::word_t trap_cause, // mcause, bit 31 for interrupts
    input  riscv_pkg::word_t trap_value,
    input  logic mret,
    input  logic [$clog2(core_uarch_pkg::COMMIT_LIMIT+1)-1:0] retire_count,

    // Synchronous interrupt levels, sampled into mip on every edge.
    input  logic soft_irq,
    input  logic timer_irq,
    input  logic external_irq,
    // dcache_if write-back error report: one-cycle pulse and the lost line.
    input  logic writeback_failed,
    input  riscv_pkg::word_t writeback_failed_line,

    output riscv_pkg::word_t mtvec,
    output riscv_pkg::word_t mepc,
    output riscv_pkg::word_t mie,
    output logic global_interrupt_enable, // mstatus.MIE
    output riscv_pkg::word_t enabled_pending, // mie & mip, machine bits only
    output logic wake_pending_out, // registered |enabled_pending
    output logic irq_ready_out // registered global_interrupt_enable && |enabled_pending
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    // MXL=1 (XLEN 32) in [31:30], the extension letters in [25:0].
    localparam word_t MISA = {2'b01, 4'b0, ISA_EXTENSIONS};
    localparam int RETIRE_W = $clog2(COMMIT_LIMIT + 1);

    csr_state_t state;
    csr_state_t next_state;
    word_t mip; // stored device levels with WBEIP from MWBERR.VALID
    // minstret plus a retirement count. The counts arrive late in the cycle
    // (execute's commit decision), so they feed no adder: they select a sum of
    // the RETIRE_W low bits, whose carry selects the upper bits or one more.
    logic [63:RETIRE_W] instret_upper_plus; // the upper bits plus one
    logic [COMMIT_LIMIT:0][RETIRE_W:0] instret_lower; // low bits plus each count, with the carry
    logic [RETIRE_W:0] lower_now;
    logic [RETIRE_W:0] lower_next;
    logic [63:0] instret_now; // minstret including older same-cycle retirements
    logic [63:0] instret_next; // minstret including every retirement of this cycle

    assign mip = state.mip | (word_t'(state.mwberr[0]) << MIP_WBEIP_BIT);

    assign instret_upper_plus = state.minstret[63:RETIRE_W] + 1'b1;

    for (genvar count = 0; count <= COMMIT_LIMIT; count++) begin : instret_sums
        assign instret_lower[count] = {1'b0, state.minstret[RETIRE_W-1:0]} + (RETIRE_W + 1)'(count);
    end

    // The system response that carries the read value feeds the commit
    // decision that produces retire_count, so the two selections sit in
    // separate blocks; one block would read to the simulator as a loop.
    always_comb begin
        lower_now = instret_lower[0];
        for (int count = 0; count <= COMMIT_LIMIT; count++) begin
            if (read_retired_before == RETIRE_W'(count)) begin
                lower_now = instret_lower[count];
            end
        end
        instret_now = {lower_now[RETIRE_W] ? instret_upper_plus : state.minstret[63:RETIRE_W],
            lower_now[RETIRE_W-1:0]};
    end

    always_comb begin
        lower_next = instret_lower[0];
        for (int count = 0; count <= COMMIT_LIMIT; count++) begin
            if (retire_count == RETIRE_W'(count)) begin
                lower_next = instret_lower[count];
            end
        end
        instret_next = {lower_next[RETIRE_W] ? instret_upper_plus : state.minstret[63:RETIRE_W],
            lower_next[RETIRE_W-1:0]};
    end

    assign mtvec = state.mtvec;
    assign mepc = state.mepc;
    assign mie = state.mie;
    assign global_interrupt_enable = state.mstatus[MSTATUS_MIE_BIT];
    assign enabled_pending = state.mie & mip & MIE_MACHINE_MASK;

    logic wake_pending_r;
    logic irq_ready_r;
    logic next_wake_pending;

    assign next_wake_pending = |(next_state.mie &
        (next_state.mip | (word_t'(next_state.mwberr[0]) << MIP_WBEIP_BIT)) & MIE_MACHINE_MASK);
    assign wake_pending_out = wake_pending_r;
    assign irq_ready_out = irq_ready_r;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= '0;
            state.mstatus <= MSTATUS_MPP_MASK;
            wake_pending_r <= 1'b0;
            irq_ready_r <= 1'b0;
        end
        else begin
            state <= next_state;
            wake_pending_r <= next_wake_pending;
            irq_ready_r <= next_state.mstatus[MSTATUS_MIE_BIT] && next_wake_pending;
        end
    end

    // instret_now settles last, so it joins the read behind the other CSRs,
    // whose writes do not wait for it.
    word_t settled_value; // the value read, unless that is half of minstret
    logic reads_minstret;
    logic reads_minstreth;
    logic reads_any_minstret;
    (* max_fanout = 16 *) logic [3:0] settled_sel;
    word_t [15:0] settled_table;
    word_t instret_read_value;

    // minstret's user alias is instret (0xC02).
    assign reads_minstret = read_address == CSR_MINSTRET || read_address == 12'hC02;
    assign reads_minstreth = read_address == CSR_MINSTRETH || read_address == 12'hC82;
    assign reads_any_minstret = reads_minstret || reads_minstreth;

    // Encode the 12-bit CSR address into a compact 4-bit index so the 32-bit
    // read mux synthesizes as a balanced 16:1 tree instead of a deep chain.
    always_comb begin : decode_settled_csr
        case (read_address)
            CSR_MSTATUS: begin
                settled_sel = 4'd0;
            end

            CSR_MIE: begin
                settled_sel = 4'd1;
            end

            CSR_MTVEC: begin
                settled_sel = 4'd2;
            end

            CSR_MSCRATCH: begin
                settled_sel = 4'd3;
            end

            CSR_MEPC: begin
                settled_sel = 4'd4;
            end

            CSR_MCAUSE: begin
                settled_sel = 4'd5;
            end

            CSR_MTVAL: begin
                settled_sel = 4'd6;
            end

            CSR_MIP: begin
                settled_sel = 4'd7;
            end

            CSR_MISA: begin
                settled_sel = 4'd8;
            end

            CSR_MHARTID: begin
                settled_sel = 4'd9;
            end

            CSR_MWBERR: begin
                settled_sel = 4'd10;
            end

            // mcycle and its user alias cycle (0xC00).
            CSR_MCYCLE, 12'hC00: begin
                settled_sel = 4'd11;
            end

            CSR_MCYCLEH, 12'hC80: begin
                settled_sel = 4'd12;
            end

            // MSTATUSH, mcounteren, menvcfg(h), mcountinhibit and the ID
            // registers read zero. minstret and minstreth join below.
            default: begin
                settled_sel = 4'd15;
            end
        endcase

        settled_table = '0;
        settled_table[0] = state.mstatus;
        settled_table[1] = state.mie;
        settled_table[2] = state.mtvec;
        settled_table[3] = state.mscratch;
        settled_table[4] = state.mepc;
        settled_table[5] = state.mcause;
        settled_table[6] = state.mtval;
        settled_table[7] = mip;
        settled_table[8] = MISA;
        settled_table[9] = HART_ID;
        settled_table[10] = state.mwberr;
        settled_table[11] = state.mcycle[31:0];
        settled_table[12] = state.mcycle[63:32];
        settled_value = settled_table[settled_sel];
    end

    // Select the half of minstret for each possible retired_before count in
    // parallel with settled_value so non-minstret CSRs bypass the count mux.
    always_comb begin : select_read_value
        instret_read_value = reads_minstret ? instret_now[31:0] : instret_now[63:32];
        read_value = reads_any_minstret ? instret_read_value : settled_value;
    end

    logic writes_mcycle;
    logic writes_minstret;
    logic software_mie; // mstatus.MIE after the software write
    logic software_mpie;
    // The write before the WARL rules. Each CSR applies its own rules below, so
    // the late write_operand passes no select over write_address.
    word_t operated; // unless write_address is half of minstret
    word_t instret_operated; // for that half

    assign writes_mcycle = write_enable && (write_address == CSR_MCYCLE || write_address == CSR_MCYCLEH);
    assign writes_minstret = write_enable && (write_address == CSR_MINSTRET || write_address == CSR_MINSTRETH);
    assign operated = csr_operate(write_op, settled_value, write_operand);
    assign instret_operated = csr_operate(write_op, read_value, write_operand);

    logic write_is_mwberr;
    logic mwberr_v_after_sw_if0;
    logic mwberr_v_after_sw_if1;
    logic mwberr_v_after_sw;

    assign write_is_mwberr = write_enable && write_address == CSR_MWBERR;
    assign mwberr_v_after_sw_if0 = state.mwberr[0] && !(write_is_mwberr && write_op == CSR_WRITE);
    assign mwberr_v_after_sw_if1 = state.mwberr[0] && !(write_is_mwberr && write_op == CSR_CLEAR);
    assign mwberr_v_after_sw = write_operand[0] ? mwberr_v_after_sw_if1 : mwberr_v_after_sw_if0;

    always_comb begin
        word_t written_mstatus;

        written_mstatus = csr_apply_write(CSR_MSTATUS, state.mstatus, operated);
        next_state = state;
        software_mie = state.mstatus[MSTATUS_MIE_BIT];
        software_mpie = state.mstatus[MSTATUS_MPIE_BIT];

        if (write_enable) begin
            case (write_address)
                CSR_MSTATUS: begin
                    software_mie = written_mstatus[MSTATUS_MIE_BIT];
                    software_mpie = written_mstatus[MSTATUS_MPIE_BIT];
                end

                CSR_MIE: begin
                    next_state.mie = csr_apply_write(CSR_MIE, state.mie, operated);
                end

                CSR_MTVEC: begin
                    next_state.mtvec = csr_apply_write(CSR_MTVEC, state.mtvec, operated);
                end

                CSR_MSCRATCH: begin
                    next_state.mscratch = csr_apply_write(CSR_MSCRATCH, state.mscratch, operated);
                end

                CSR_MEPC: begin
                    next_state.mepc = csr_apply_write(CSR_MEPC, state.mepc, operated);
                end

                CSR_MCAUSE: begin
                    next_state.mcause = csr_apply_write(CSR_MCAUSE, state.mcause, operated);
                end

                CSR_MTVAL: begin
                    next_state.mtval = csr_apply_write(CSR_MTVAL, state.mtval, operated);
                end

                CSR_MWBERR: begin
                    next_state.mwberr[1:0] = state.mwberr[1:0] & operated[1:0];
                end

                default: begin
                end
            endcase
        end

        // A lost line after a same-edge software clear starts a new record.
        if (writeback_failed) begin
            if (mwberr_v_after_sw) begin
                next_state.mwberr[1] = 1'b1;
            end
            else begin
                next_state.mwberr = {writeback_failed_line[31:2], 1'b0, 1'b1};
            end
        end

        // mcycle counts every edge. Writing either half replaces that half
        // and suppresses the whole increment; the other half keeps its value.
        if (!writes_mcycle) begin
            next_state.mcycle = state.mcycle + 64'd1;
        end
        else if (write_address == CSR_MCYCLE) begin
            next_state.mcycle[31:0] = csr_apply_write(CSR_MCYCLE, state.mcycle[31:0], operated);
        end
        else begin
            next_state.mcycle[63:32] = csr_apply_write(CSR_MCYCLEH, state.mcycle[63:32], operated);
        end

        // The writing instruction is the youngest to retire on this edge. Its
        // write replaces one half and suppresses its own increment; older
        // retirements on the same edge still count, including a carry into
        // the half it leaves alone.
        if (!writes_minstret) begin
            next_state.minstret = instret_next;
        end
        else begin
            next_state.minstret = instret_now;
            if (write_address == CSR_MINSTRET) begin
                next_state.minstret[31:0] = csr_apply_write(CSR_MINSTRET, state.minstret[31:0], instret_operated);
            end
            else begin
                next_state.minstret[63:32] = csr_apply_write(CSR_MINSTRETH, state.minstret[63:32], instret_operated);
            end
        end

        // Trap entry follows a same-edge software write and overrides it.
        if (trap_enter) begin
            next_state.mepc = {trap_pc[31:PC_ZERO_BITS], PC_ZERO_BITS'(0)};
            next_state.mcause = trap_cause;
            next_state.mtval = trap_value;
            software_mpie = software_mie;
            software_mie = 1'b0;
        end

        if (mret) begin
            software_mie = software_mpie;
            software_mpie = 1'b1;
        end

        next_state.mstatus = MSTATUS_MPP_MASK;
        next_state.mstatus[MSTATUS_MIE_BIT] = software_mie;
        next_state.mstatus[MSTATUS_MPIE_BIT] = software_mpie;

        // Levels are stored whatever the enables; software cannot clear them.
        next_state.mip = '0;
        next_state.mip[MIP_MSIP_BIT] = soft_irq;
        next_state.mip[MIP_MTIP_BIT] = timer_irq;
        next_state.mip[MIP_MEIP_BIT] = external_irq;
    end
endmodule
`endif // CSR_FILE_SV
