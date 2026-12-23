`include "riscv_pkg.vh"
`include "trap_causes_pkg.vh"
`include "core_uarch_pkg.vh"

// Machine CSR state of the SERV tile, on clk with asynchronous active-low n_rst.
// mtvec, mscratch, mepc and mtval live in SERV's register file instead:
// native reports their addresses, and read_data is zero for them.
// address selects read_data, exists and native combinationally. Each of write,
// retired, trap_enter and mret is a one-cycle event at the end of an
// instruction; trap_enter excludes the other three. A software write to a
// counter replaces that edge's increment.
// An instruction samples read_data many cycles before its write. updating is
// high from the sampling edge through write, and the two CSRs that change on
// their own stay as sampled meanwhile: MWBERR records a loss after the write,
// and a set or clear of mcycle or mcycleh pauses mcycle.
// MWBERR (0x7c0) records D-cache write-back failures: [31:2] LINE, the first
// lost line's address; [1] OVERFLOW, another line was lost while VALID was
// set; [0] VALID, raises mip bit 16 (IRQ_WRITEBACK_ERROR). Writing 0 clears
// VALID or OVERFLOW; writing 1 and writes to LINE have no effect.
module serv_csr_file #(
    parameter logic [31:0] HART_ID = 0
)(
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    input logic writeback_failed, // one-cycle pulse per lost D-cache line
    input logic [31:0] writeback_failed_line, // that line's byte address
    input logic [11:0] address,
    output logic [31:0] read_data,
    output logic exists,
    output logic native,
    input logic updating,
    input logic modifies, // the write sets or clears bits of the sampled value
    input logic write,
    input logic [31:0] write_data,
    input logic retired,
    input logic mret,
    input logic trap_enter,
    input logic [31:0] trap_cause,
    output logic wakeup, // a locally enabled interrupt is pending, whatever MIE holds
    output logic interrupt, // wakeup with global MIE set
    output logic [31:0] interrupt_cause, // meaningful with wakeup
    output logic any_enabled // mie is nonzero
);
    import riscv_pkg::*;
    import trap_causes_pkg::*;

    logic global_enable; // mstatus.MIE
    logic previous_enable; // mstatus.MPIE
    logic software_enable;
    logic timer_enable;
    logic external_enable;
    logic writeback_enable;
    logic software_pending;
    logic timer_pending;
    logic external_pending;
    logic writeback_pending;
    logic [31:0] mwberr;
    logic [1:0] mwberr_flags; // OVERFLOW and VALID after a software write on this edge
    logic mwberr_hold; // a write of MWBERR has sampled it
    logic deferred_valid; // a line lost during the hold waits for its end
    logic deferred_overflow; // more than one line was lost during the hold
    logic [31:2] deferred_line; // the first of them
    logic record_valid; // MWBERR records a lost line on this edge
    logic record_overflow;
    logic [31:2] record_line;
    logic [31:0] mcause;
    logic [63:0] mcycle;
    logic mcycle_hold; // a set or clear of mcycle or mcycleh has sampled it
    logic [63:0] minstret;
    logic cycle_inhibit; // mcountinhibit.CY
    logic instret_inhibit; // mcountinhibit.IR

    assign software_pending = soft_irq && software_enable;
    assign timer_pending = timer_irq && timer_enable;
    assign external_pending = external_irq && external_enable;
    assign writeback_pending = mwberr[0] && writeback_enable;
    assign wakeup = software_pending || timer_pending || external_pending || writeback_pending;
    assign interrupt = wakeup && global_enable;
    assign any_enabled = software_enable || timer_enable || external_enable || writeback_enable;

    // Among pending enabled interrupts: write-back error, external, software, then timer.
    always_comb begin
        if (writeback_pending) begin
            interrupt_cause = INTERRUPT_BIT | 32'(IRQ_WRITEBACK_ERROR);
        end
        else if (external_pending) begin
            interrupt_cause = INTERRUPT_BIT | 32'(IRQ_EXTERNAL);
        end
        else if (software_pending) begin
            interrupt_cause = INTERRUPT_BIT | 32'(IRQ_SOFTWARE);
        end
        else begin
            interrupt_cause = INTERRUPT_BIT | 32'(IRQ_TIMER);
        end
    end

    always_comb begin : read_mux
        exists = 1'b1;
        native = 1'b0;
        read_data = '0;
        case (address)
            CSR_MSTATUS: begin // MPP (bits 12:11) is always M.
                read_data = {19'b0, 2'b11, 3'b0, previous_enable, 3'b0, global_enable, 3'b0};
            end

            CSR_MISA: begin // MXL is 1, for XLEN 32.
                read_data = {2'b01, 4'b0, core_uarch_pkg::ISA_EXTENSIONS};
            end

            CSR_MIE: begin
                read_data = {15'b0, writeback_enable, 4'b0, external_enable, 3'b0, timer_enable, 3'b0, software_enable, 3'b0};
            end

            CSR_MIP: begin
                read_data = {15'b0, mwberr[0], 4'b0, external_irq, 3'b0, timer_irq, 3'b0, soft_irq, 3'b0};
            end

            CSR_MTVEC, CSR_MSCRATCH, CSR_MEPC, CSR_MTVAL: begin
                native = 1'b1;
            end

            CSR_MCAUSE: begin
                read_data = mcause;
            end

            // mcounteren, mstatush, menvcfg, menvcfgh, mvendorid, marchid, mimpid, mconfigptr
            12'h306, CSR_MSTATUSH, 12'h30a, 12'h31a, 12'hf11, 12'hf12, 12'hf13, 12'hf15: begin
                read_data = '0;
            end

            12'h320: begin // mcountinhibit
                read_data = {29'b0, instret_inhibit, 1'b0, cycle_inhibit};
            end

            CSR_MWBERR: begin
                read_data = mwberr;
            end

            CSR_MCYCLE, 12'hc00: begin // mcycle, cycle
                read_data = mcycle[31:0];
            end

            CSR_MCYCLEH, 12'hc80: begin // mcycleh, cycleh
                read_data = mcycle[63:32];
            end

            CSR_MINSTRET, 12'hc02: begin // minstret, instret
                read_data = minstret[31:0];
            end

            CSR_MINSTRETH, 12'hc82: begin // minstreth, instreth
                read_data = minstret[63:32];
            end

            CSR_MHARTID: begin
                read_data = HART_ID;
            end

            default: begin
                exists = 1'b0;
            end
        endcase
    end

    assign mwberr_flags = write && address == CSR_MWBERR ? mwberr[1:0] & write_data[1:0] : mwberr[1:0];
    assign mwberr_hold = updating && address == CSR_MWBERR;
    assign mcycle_hold = updating && modifies && address inside {CSR_MCYCLE, CSR_MCYCLEH};

    assign record_valid = !mwberr_hold && (deferred_valid || writeback_failed);
    assign record_overflow = deferred_valid && (deferred_overflow || writeback_failed);
    assign record_line = deferred_valid ? deferred_line : writeback_failed_line[31:2];

    always_ff @(posedge clk or negedge n_rst) begin : deferred_loss
        if (!n_rst) begin
            deferred_valid <= 1'b0;
            deferred_overflow <= 1'b0;
            deferred_line <= '0;
        end
        else if (!mwberr_hold) begin
            deferred_valid <= 1'b0;
            deferred_overflow <= 1'b0;
        end
        else if (writeback_failed) begin
            deferred_valid <= 1'b1;
            deferred_overflow <= deferred_valid;
            if (!deferred_valid) begin
                deferred_line <= writeback_failed_line[31:2];
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : machine_state
        if (!n_rst) begin
            global_enable <= 1'b0;
            previous_enable <= 1'b0;
            software_enable <= 1'b0;
            timer_enable <= 1'b0;
            external_enable <= 1'b0;
            writeback_enable <= 1'b0;
            mwberr <= '0;
            mcause <= '0;
            mcycle <= '0;
            minstret <= '0;
            cycle_inhibit <= 1'b0;
            instret_inhibit <= 1'b0;
        end
        else begin
            if (!cycle_inhibit && !mcycle_hold) begin
                mcycle <= mcycle + 64'd1;
            end

            if (retired && !instret_inhibit) begin
                minstret <= minstret + 64'd1;
            end

            if (record_valid && !mwberr_flags[0]) begin
                mwberr <= {record_line, record_overflow, 1'b1};
            end
            else begin
                mwberr[1:0] <= {mwberr_flags[1] || record_valid, mwberr_flags[0]};
            end

            if (trap_enter) begin
                previous_enable <= global_enable;
                global_enable <= 1'b0;
                mcause <= trap_cause;
            end

            if (mret) begin
                global_enable <= previous_enable;
                previous_enable <= 1'b1;
            end

            if (write) begin
                case (address)
                    CSR_MSTATUS: begin
                        global_enable <= write_data[3];
                        previous_enable <= write_data[7];
                    end

                    CSR_MIE: begin
                        software_enable <= write_data[3];
                        timer_enable <= write_data[7];
                        external_enable <= write_data[11];
                        writeback_enable <= write_data[16];
                    end

                    CSR_MCAUSE: begin
                        mcause <= write_data;
                    end

                    12'h320: begin // mcountinhibit
                        cycle_inhibit <= write_data[0];
                        instret_inhibit <= write_data[2];
                    end

                    CSR_MCYCLE: begin
                        mcycle <= {mcycle[63:32], write_data};
                    end

                    CSR_MCYCLEH: begin
                        mcycle <= {write_data, mcycle[31:0]};
                    end

                    CSR_MINSTRET: begin
                        minstret <= {minstret[63:32], write_data};
                    end

                    CSR_MINSTRETH: begin
                        minstret <= {write_data, minstret[31:0]};
                    end

                    default: begin
                        ; // The remaining CSRs are constant or hardware-controlled.
                    end
                endcase
            end
        end
    end
endmodule
