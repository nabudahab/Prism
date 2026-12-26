`include "riscv_pkg.vh"
`include "trap_causes_pkg.vh"
`include "core_uarch_pkg.vh"

// Machine CSR state of the SERV tile, on clk with asynchronous active-low n_rst.
// mtvec, mscratch, mepc and mtval live in SERV's register file instead:
// native reports their addresses.
//
// SERV reads and writes a CSR in one pass, W bits per clock and least
// significant bits first. access marks the clocks of that pass and beat numbers
// them. read_bits is the old value at beat, combinationally, and SERV returns
// write_bits in the same clock: the new value, or the old one when the
// instruction does not write. A trap has such a pass too, marked by trap_access,
// which writes mcause.
//
// boundary is high for one cycle after each instruction or trap. trapped tells
// which one ended; mret, writes and address describe an ended instruction. The
// interrupt inputs are sampled at a boundary, and on every edge while sleeping,
// so pending interrupts and cause hold still between boundaries.
//
// mcycle and minstret circulate through W-bit shift registers, one rotation per
// 64/W clocks. Each rotation adds the clocks and retirements of one rotation.
// aligned is low until an instruction that SERV receives in this cycle reads its
// counter from the first bit of a rotation, so the value is exact.
//
// MWBERR (0x7c0) records D-cache write-back failures: [31:2] LINE, the first
// lost line's address; [1] OVERFLOW, another line was lost while VALID was
// set; [0] VALID, raises mip bit 16 (IRQ_WRITEBACK_ERROR). Writing 0 clears
// VALID or OVERFLOW; writing 1 and writes to LINE have no effect. A line lost
// while an instruction reads MWBERR is recorded after its pass.
module serv_csr_file #(
    parameter logic [31:0] HART_ID = 0,
    localparam int W = core_uarch_pkg::DATAPATH_BITS,
    localparam int BEAT_W = $clog2(32 / W)
)(
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    input logic writeback_failed, // one-cycle pulse per lost D-cache line
    input logic [31:0] writeback_failed_line, // that line's byte address
    input logic [11:0] address,
    output logic exists,
    output logic native,
    input logic selected, // the instruction accesses a CSR of this module
    input logic writes, // it can change the CSR
    output logic aligned,
    input logic [BEAT_W-1:0] beat,
    input logic access,
    input logic trap_access,
    output logic [W-1:0] read_bits, // meaningful with selected
    input logic [W-1:0] write_bits,
    input logic boundary,
    input logic trapped,
    input logic mret,
    input logic sleeping,
    input logic [3:0] exception, // mcause code of a trap that is not an interrupt
    output logic [31:0] cause, // mcause of the trap in progress
    output logic wakeup, // a locally enabled interrupt is pending, whatever MIE holds
    output logic interrupt, // wakeup with global MIE set
    output logic any_enabled // mie is nonzero
);
    import riscv_pkg::*;
    import trap_causes_pkg::*;

    localparam int PHASES = 64 / W; // clocks in one rotation of the counters
    localparam int PHASE_W = $clog2(PHASES);
    localparam int ACCESS_DELAY = 3; // clocks from SERV's acknowledge to beat 0

    logic global_enable; // mstatus.MIE
    logic previous_enable; // mstatus.MPIE
    logic software_enable;
    logic timer_enable;
    logic external_enable;
    logic writeback_enable;
    logic software_sample; // interrupt levels at the last boundary
    logic timer_sample;
    logic external_sample;
    logic writeback_sample;
    logic software_pending;
    logic timer_pending;
    logic external_pending;
    logic writeback_pending;
    logic cycle_inhibit; // mcountinhibit.CY
    logic instret_inhibit; // mcountinhibit.IR
    logic instret_inhibited; // IR before the instruction in progress

    logic [31:0] fixed; // the addressed CSR, except mcause and the counters
    logic [31:0] mcause;
    logic mcause_valid; // mcause has been written since reset
    logic mcause_selected;

    logic [PHASE_W-1:0] phase; // rotation clock; bits phase*W and up leave the shift registers
    logic counters_valid; // one rotation since reset has zeroed the shift registers
    logic counter_selected;
    logic instret_selected;
    logic [63:0] mcycle;
    logic [W-1:0] mcycle_sum;
    logic mcycle_carry;
    logic mcycle_carry_out;
    logic [63:0] minstret;
    logic [W-1:0] minstret_sum;
    logic minstret_carry;
    logic minstret_carry_out;
    logic retired; // an instruction that minstret counts has ended
    logic retired_once; // retirements since the last rotation began, at most two
    logic retired_twice;

    logic [31:0] mwberr;
    logic mwberr_hold; // SERV reads MWBERR
    logic deferred_valid; // a line lost during the hold waits for its end
    logic deferred_overflow; // more than one line was lost during the hold
    logic [31:2] deferred_line; // the first of them
    logic record_valid; // MWBERR records a lost line on this edge
    logic record_overflow;
    logic [31:2] record_line;

    // The pass writes CSR bit number index in this clock.
    function automatic logic at(input int index);
        return beat == BEAT_W'(index / W);
    endfunction

    assign software_pending = software_sample && software_enable;
    assign timer_pending = timer_sample && timer_enable;
    assign external_pending = external_sample && external_enable;
    assign writeback_pending = writeback_sample && writeback_enable;
    assign wakeup = software_pending || timer_pending || external_pending || writeback_pending;
    assign interrupt = wakeup && global_enable;
    assign any_enabled = software_enable || timer_enable || external_enable || writeback_enable;

    // Among pending enabled interrupts: write-back error, external, software, then timer.
    always_comb begin
        if (!interrupt) begin
            cause = 32'(exception);
        end
        else if (writeback_pending) begin
            cause = INTERRUPT_BIT | 32'(IRQ_WRITEBACK_ERROR);
        end
        else if (external_pending) begin
            cause = INTERRUPT_BIT | 32'(IRQ_EXTERNAL);
        end
        else if (software_pending) begin
            cause = INTERRUPT_BIT | 32'(IRQ_SOFTWARE);
        end
        else begin
            cause = INTERRUPT_BIT | 32'(IRQ_TIMER);
        end
    end

    always_comb begin : read_mux
        exists = 1'b1;
        native = 1'b0;
        fixed = '0;
        case (address)
            CSR_MSTATUS: begin // MPP (bits 12:11) is always M.
                fixed = {19'b0, 2'b11, 3'b0, previous_enable, 3'b0, global_enable, 3'b0};
            end

            CSR_MISA: begin // MXL is 1, for XLEN 32.
                fixed = {2'b01, 4'b0, core_uarch_pkg::ISA_EXTENSIONS};
            end

            CSR_MIE: begin
                fixed = {15'b0, writeback_enable, 4'b0, external_enable, 3'b0, timer_enable, 3'b0, software_enable, 3'b0};
            end

            CSR_MIP: begin
                fixed = {15'b0, writeback_sample, 4'b0, external_sample, 3'b0, timer_sample, 3'b0, software_sample, 3'b0};
            end

            CSR_MTVEC, CSR_MSCRATCH, CSR_MEPC, CSR_MTVAL: begin
                native = 1'b1;
            end

            // mcounteren, mstatush, menvcfg, menvcfgh, mvendorid, marchid, mimpid, mconfigptr
            12'h306, CSR_MSTATUSH, 12'h30a, 12'h31a, 12'hf11, 12'hf12, 12'hf13, 12'hf15: begin
                fixed = '0;
            end

            12'h320: begin // mcountinhibit
                fixed = {29'b0, instret_inhibit, 1'b0, cycle_inhibit};
            end

            CSR_MWBERR: begin
                fixed = mwberr;
            end

            // mcycle, cycle, minstret and instret with their high halves
            CSR_MCAUSE, CSR_MCYCLE, 12'hc00, CSR_MCYCLEH, 12'hc80, CSR_MINSTRET, 12'hc02, CSR_MINSTRETH, 12'hc82: begin
                fixed = '0;
            end

            CSR_MHARTID: begin
                fixed = HART_ID;
            end

            default: begin
                exists = 1'b0;
            end
        endcase
    end

    // Decode for addresses that exist: 0xb.. and 0xc.. are the counters, with
    // bit 1 set for minstret and bit 7 for the high half.
    assign counter_selected = selected && address[11] && !(address[10] && address[8]);
    assign instret_selected = counter_selected && address[1];
    assign mcause_selected = selected && address == CSR_MCAUSE;
    assign aligned = !counter_selected ||
        phase == PHASE_W'((address[7] ? PHASES / 2 : PHASES) - ACCESS_DELAY);

    always_comb begin : read_beat
        read_bits = fixed[32'(beat) * W +: W];
        if (mcause_selected) begin
            read_bits = mcause[W-1:0] & {W{mcause_valid}};
        end
        else if (counter_selected) begin
            read_bits = instret_selected ? minstret_sum : mcycle_sum;
        end
    end

    // mcycle gains PHASES on each rotation, which is a one at bit log2(PHASES).
    // minstret gains its retirements at bit 0.
    assign {mcycle_carry_out, mcycle_sum} = (W + 1)'(mcycle[W-1:0] & {W{counters_valid}}) + (W + 1)'(mcycle_carry);
    assign {minstret_carry_out, minstret_sum} = (W + 1)'(minstret[W-1:0] & {W{counters_valid}}) +
        (W + 1)'(minstret_carry) + (W + 1)'(retired_twice && phase == '0);

    // A write of minstret replaces that instruction's own increment.
    assign retired = boundary && !trapped && !instret_inhibited && !(instret_selected && writes);

    always_ff @(posedge clk or negedge n_rst) begin : counter_control
        if (!n_rst) begin
            phase <= '0;
            counters_valid <= 1'b0;
            mcycle_carry <= 1'b0;
            minstret_carry <= 1'b0;
            retired_once <= 1'b0;
            retired_twice <= 1'b0;
        end
        else begin
            phase <= phase + PHASE_W'(1);
            mcycle_carry <= mcycle_carry_out || (phase == PHASE_W'(PHASE_W / W - 1) && !cycle_inhibit);
            minstret_carry <= minstret_carry_out;
            retired_once <= retired_once || retired;
            retired_twice <= (retired_twice && phase != '0) || (retired_once && retired);
            if (phase == '1) begin
                counters_valid <= 1'b1;
                mcycle_carry <= 1'b0;
                minstret_carry <= retired_once;
                retired_once <= retired;
                retired_twice <= retired_twice;
            end
        end
    end

    // Shift registers without reset, so an FPGA can build them from LUT memory.
    always_ff @(posedge clk) begin : counter_rotation
        mcycle <= {access && counter_selected && !instret_selected ? write_bits : mcycle_sum, mcycle[63:W]};
        minstret <= {access && instret_selected ? write_bits : minstret_sum, minstret[63:W]};
    end

    always_ff @(posedge clk) begin : cause_rotation
        if (trap_access || (access && mcause_selected)) begin
            mcause <= {trap_access ? cause[32'(beat) * W +: W] : write_bits, mcause[31:W]};
        end
    end

    assign mwberr_hold = access && address == CSR_MWBERR;
    assign record_valid = !mwberr_hold && (deferred_valid || writeback_failed);
    assign record_overflow = deferred_valid && (deferred_overflow || writeback_failed);
    assign record_line = deferred_valid ? deferred_line : writeback_failed_line[31:2];

    always_ff @(posedge clk or negedge n_rst) begin : writeback_error
        if (!n_rst) begin
            mwberr <= '0;
            deferred_valid <= 1'b0;
            deferred_overflow <= 1'b0;
            deferred_line <= '0;
        end
        else begin
            if (record_valid && !mwberr[0]) begin
                mwberr <= {record_line, record_overflow, 1'b1};
            end
            else if (record_valid) begin
                mwberr[1] <= 1'b1;
            end

            if (!mwberr_hold) begin
                deferred_valid <= 1'b0;
                deferred_overflow <= 1'b0;
            end
            else begin
                if (at(0) && !write_bits[0]) begin
                    mwberr[0] <= 1'b0;
                end

                if (at(1) && !write_bits[1 % W]) begin
                    mwberr[1] <= 1'b0;
                end

                if (writeback_failed) begin
                    deferred_valid <= 1'b1;
                    deferred_overflow <= deferred_valid;
                    if (!deferred_valid) begin
                        deferred_line <= writeback_failed_line[31:2];
                    end
                end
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
            software_sample <= 1'b0;
            timer_sample <= 1'b0;
            external_sample <= 1'b0;
            writeback_sample <= 1'b0;
            cycle_inhibit <= 1'b0;
            instret_inhibit <= 1'b0;
            instret_inhibited <= 1'b0;
            mcause_valid <= 1'b0;
        end
        else begin
            if (boundary || sleeping) begin
                software_sample <= soft_irq;
                timer_sample <= timer_irq;
                external_sample <= external_irq;
                writeback_sample <= mwberr[0];
            end

            if (boundary) begin
                instret_inhibited <= instret_inhibit;
                if (trapped) begin
                    previous_enable <= global_enable;
                    global_enable <= 1'b0;
                end
                else if (mret) begin
                    global_enable <= previous_enable;
                    previous_enable <= 1'b1;
                end

                if (trapped || mcause_selected) begin
                    mcause_valid <= 1'b1;
                end
            end

            if (access) begin
                case (address)
                    CSR_MSTATUS: begin
                        if (at(3)) begin
                            global_enable <= write_bits[3 % W];
                        end

                        if (at(7)) begin
                            previous_enable <= write_bits[7 % W];
                        end
                    end

                    CSR_MIE: begin
                        if (at(3)) begin
                            software_enable <= write_bits[3 % W];
                        end

                        if (at(7)) begin
                            timer_enable <= write_bits[7 % W];
                        end

                        if (at(11)) begin
                            external_enable <= write_bits[11 % W];
                        end

                        if (at(16)) begin
                            writeback_enable <= write_bits[16 % W];
                        end
                    end

                    12'h320: begin // mcountinhibit
                        if (at(0)) begin
                            cycle_inhibit <= write_bits[0];
                        end

                        if (at(2)) begin
                            instret_inhibit <= write_bits[2 % W];
                        end
                    end

                    default: begin
                        ; // The other CSRs are constant or written above.
                    end
                endcase
            end
        end
    end
endmodule
