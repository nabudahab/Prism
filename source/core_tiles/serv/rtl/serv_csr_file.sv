`include "riscv_pkg.vh"
`include "trap_causes_pkg.vh"
`include "core_uarch_pkg.vh"

// Machine CSR state of the SERV tile, on clk with asynchronous active-low n_rst.
// mtvec, mscratch, mepc and mtval live in SERV's register file instead:
// native reports their addresses.
//
// SERV reads and writes a CSR in one pass, W bits per clock and least
// significant bits first. access marks the clocks of that pass. slot counts them
// from 2 and wraps. read_bits is the old value, combinationally, and SERV returns
// write_bits in the same clock: the new value, or the old one when the
// instruction does not write. A trap has such a pass too, marked by trap_access,
// which writes mcause.
//
// requesting is high while SERV waits for an instruction, and boundary in its first
// cycle. trapped tells whether a trap or an instruction ended; mret, writes and
// address describe an ended instruction. The interrupt inputs are sampled while an
// instruction executes and while sleeping, until one is due. They hold from the
// request to the end of a trap, so that cause names the interrupt that SERV took, and
// while SERV reads mip up to its last interrupt bit, so that mip reads as one sample.
//
// mstatus and mie are rings of the bits they implement. The clock of such a bit
// moves the ring by one place, so the bit leaves, its new value enters and a pass
// restores the order. During the pass the ring is out of order, and nothing uses
// the interrupt outputs.
//
// mcycle and minstret circulate through W-bit shift registers, one rotation per
// 64/W clocks. Each rotation adds the clocks and retirements of one rotation.
// aligned is low until an instruction that SERV receives in this cycle reads its
// counter from the first bit of a rotation, so the value is exact. An access to
// mcountinhibit waits for the same clock, so mcycle counts or skips whole rotations.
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
    input logic [BEAT_W-1:0] slot,
    input logic access,
    input logic trap_access,
    output logic [W-1:0] read_bits, // meaningful with selected
    input logic [W-1:0] write_bits,
    input logic requesting,
    input logic boundary,
    input logic trapped,
    input logic mret,
    input logic sleeping,
    input logic interrupted, // the trap in progress is an interrupt
    input logic [3:0] exception, // mcause code of a trap that is not an interrupt
    output logic [31:0] cause, // mcause of the trap in progress
    output logic wakeup, // a locally enabled interrupt is pending, whatever MIE holds
    output logic interrupt_ready, // wakeup with global MIE set; meaningful at a boundary and while sleeping
    output logic any_enabled // mie is nonzero
);
    import riscv_pkg::*;
    import trap_causes_pkg::*;

    localparam int PHASES = 64 / W; // clocks in one rotation of the counters
    localparam int PHASE_W = $clog2(PHASES);
    // SERV's acknowledge precedes the first clock of a pass by 3, and the adder
    // precedes the shift register's output by 1.
    localparam int ACCESS_LEAD = 2;

    logic [1:0] mstatus_ring; // MPIE, MIE
    logic [3:0] mie_ring; // write-back error, external, timer, software
    logic software_sample; // sampled interrupt levels
    logic timer_sample;
    logic external_sample;
    logic writeback_sample;
    logic software_pending;
    logic timer_pending;
    logic external_pending;
    logic writeback_pending;
    logic [4:0] code; // exception code of cause
    logic cycle_inhibit; // mcountinhibit.CY
    logic cycle_counting; // The rotation in progress adds its clocks to mcycle.
    logic instret_inhibit; // mcountinhibit.IR
    logic instret_inhibited; // IR before the instruction in progress

    logic [W-1:0] fixed_bits; // of the CSRs without a shift register
    logic [31:0] mcause;
    logic [W-1:0] cause_bits; // the part of cause that a trap writes in this clock
    logic mcause_valid; // mcause has been written since reset
    logic mstatus_shift;
    logic mie_shift;
    logic mie_input;
    logic mip_hold; // mip's interrupt bits, 3 to 16, are leaving

    // The addressed CSR. Only an address that exists and is not native is decoded,
    // so a few bits tell the CSRs apart.
    logic mstatus_selected;
    logic misa_selected;
    logic mie_selected;
    logic mip_selected;
    logic mcause_selected;
    logic inhibit_selected; // mcountinhibit
    logic mwberr_selected;
    logic counter_selected;
    logic instret_selected;
    logic hartid_selected;

    logic [PHASE_W-1:0] phase; // rotation clock; the adders work on bits phase*W and up
    logic counters_valid; // one rotation since reset has zeroed the shift registers
    logic [63:0] mcycle;
    logic [W-1:0] mcycle_sum;
    logic mcycle_carry;
    logic mcycle_carry_out;
    logic [63:0] minstret;
    logic [W-1:0] minstret_sum;
    logic minstret_carry;
    logic minstret_carry_out;
    logic retired; // an instruction that minstret counts has ended
    // Retirements since the last rotation began. They are at most two, because an
    // instruction takes more than 32/W clocks, half a rotation.
    logic retired_once;
    logic retired_twice;

    logic [31:0] mwberr;
    logic mwberr_hold; // SERV reads MWBERR
    logic deferred_valid; // a line lost during the hold waits for its end
    logic deferred_overflow; // more than one line was lost during the hold
    logic [31:2] deferred_line; // the first of them
    logic record_valid; // MWBERR records a lost line on this edge
    logic record_overflow;
    logic [31:2] record_line;

    // A bit is present when its group reaches slot. Combinational callers use
    // always_comb so that a change of slot alone reevaluates at and place.
    function automatic logic at(input int index);
        return slot == BEAT_W'(index / W + 2);
    endfunction

    // value at bit number index of a CSR, as its part of read_bits.
    function automatic logic [W-1:0] place(input int index, input logic value);
        return at(index) ? W'(value) << (index % W) : '0;
    endfunction

    assign software_pending = software_sample && mie_ring[0];
    assign timer_pending = timer_sample && mie_ring[1];
    assign external_pending = external_sample && mie_ring[2];
    assign writeback_pending = writeback_sample && mie_ring[3];
    assign wakeup = software_pending || timer_pending || external_pending || writeback_pending;
    // The ring still holds the state before a trap or MRET at the boundary that ends it.
    assign interrupt_ready = wakeup && !trapped && mstatus_ring[mret];
    assign any_enabled = mie_ring != 0;

    // Among pending enabled interrupts: write-back error, external, software, then timer.
    always_comb begin
        if (!interrupted) begin
            code = 5'(exception);
        end
        else if (writeback_pending) begin
            code = 5'(IRQ_WRITEBACK_ERROR);
        end
        else if (external_pending) begin
            code = 5'(IRQ_EXTERNAL);
        end
        else if (software_pending) begin
            code = 5'(IRQ_SOFTWARE);
        end
        else begin
            code = 5'(IRQ_TIMER);
        end
    end
    assign cause = {interrupted, 26'b0, code};

    // Every address that this tile implements; the others are illegal.
    always_comb begin : address_decode
        case (address[11:6])
            6'h0c: begin // mstatus, misa, mie, mtvec, mcounteren, menvcfg, mstatush, menvcfgh, mcountinhibit
                exists = address[5:0] inside {6'h00, 6'h01, 6'h04, 6'h05, 6'h06, 6'h0a, 6'h10, 6'h1a, 6'h20};
            end

            6'h0d: begin // mscratch, mepc, mcause, mtval, mip
                exists = address[5:0] inside {6'h00, 6'h01, 6'h02, 6'h03, 6'h04};
            end

            6'h1f, 6'h2c, 6'h2e, 6'h30, 6'h32: begin // MWBERR; mcycle, minstret, cycle, instret and their high halves
                exists = address[5:0] == 6'h00 || (address[5:0] == 6'h02 && address[11]);
            end

            6'h3c: begin // mvendorid, marchid, mimpid, mhartid, mconfigptr
                exists = address[5:0] inside {6'h11, 6'h12, 6'h13, 6'h14, 6'h15};
            end

            default: begin
                exists = 1'b0;
            end
        endcase
    end

    // Among the addresses that exist: mtvec (0x305), mscratch (0x340), mepc (0x341) and mtval (0x343).
    assign native = address[11:10] == 2'b00 &&
        (address[0] ? address[6] || address[2] : address[6] && address[2:1] == 2'b00);

    assign mstatus_selected = !address[11] && !address[6:4] && address[2:0] == 0;
    assign misa_selected = !address[11] && address[0];
    assign mie_selected = !address[11] && !address[6] && address[2:1] == 2'b10;
    assign mip_selected = address[6] && address[2];
    assign mcause_selected = address[6] && address[1];
    assign inhibit_selected = address[5];
    assign mwberr_selected = !address[11] && address[10];
    assign counter_selected = address[11] && !(address[10] && address[8]);
    assign instret_selected = counter_selected && address[1];
    assign hartid_selected = address[11] && address[2] && !address[0];

    // The CSRs that match none of these terms read zero.
    always_comb begin : fixed_read
        fixed_bits = '0;
        if (mstatus_selected) begin // MPP (bits 12:11) is always M.
            fixed_bits |= place(3, mstatus_ring[0]) | place(7, mstatus_ring[0]) | place(11, 1'b1) | place(12, 1'b1);
        end

        if (mie_selected) begin
            fixed_bits |= place(3, mie_ring[0]) | place(7, mie_ring[0]) | place(11, mie_ring[0]) | place(16, mie_ring[0]);
        end

        if (mip_selected) begin
            fixed_bits |= place(3, software_sample) | place(7, timer_sample) | place(11, external_sample) |
                place(16, writeback_sample);
        end

        if (inhibit_selected) begin
            fixed_bits |= place(0, cycle_inhibit) | place(2, instret_inhibit);
        end

        for (int index = 0; index < 32; index++) begin
            if (misa_selected) begin // MXL is 1, for XLEN 32.
                fixed_bits |= place(index, index == 30 || (index < 26 && core_uarch_pkg::ISA_EXTENSIONS[index % 26]));
            end

            if (hartid_selected) begin
                fixed_bits |= place(index, HART_ID[index]);
            end

            if (mwberr_selected) begin
                fixed_bits |= place(index, mwberr[index]);
            end
        end
    end

    always_comb begin : read_select
        read_bits = fixed_bits;
        if (counter_selected) begin
            read_bits = instret_selected ? minstret[W-1:0] : mcycle[W-1:0];
        end
        else if (mcause_selected) begin
            read_bits = mcause[W-1:0] & {W{mcause_valid}};
        end
    end

    // The high half of a counter also waits for the rotation that adds the last
    // retirement, because that one can carry into it.
    assign aligned = !(selected && (counter_selected || inhibit_selected)) || (address[7] ?
        phase == PHASE_W'(PHASES / 2 - ACCESS_LEAD) && !retired_once : phase == PHASE_W'(PHASES - ACCESS_LEAD));

    // mcycle gains PHASES on each rotation, which is a one at bit log2(PHASES).
    // minstret gains its retirements at bit 0.
    assign {mcycle_carry_out, mcycle_sum} = (W + 1)'(mcycle[2*W-1:W] & {W{counters_valid}}) + (W + 1)'(mcycle_carry);
    assign {minstret_carry_out, minstret_sum} = (W + 1)'(minstret[2*W-1:W] & {W{counters_valid}}) +
        (W + 1)'(minstret_carry) + (W + 1)'(retired_twice && phase == '0);

    // A write of minstret replaces that instruction's own increment.
    assign retired = boundary && !trapped && !instret_inhibited && !(selected && instret_selected && writes);

    always_ff @(posedge clk or negedge n_rst) begin : counter_control
        if (!n_rst) begin
            phase <= '0;
            counters_valid <= 1'b0;
            cycle_counting <= 1'b1;
            mcycle_carry <= 1'b0;
            minstret_carry <= 1'b0;
            retired_once <= 1'b0;
            retired_twice <= 1'b0;
        end
        else begin
            phase <= phase + PHASE_W'(1);
            mcycle_carry <= mcycle_carry_out || (phase == PHASE_W'(PHASE_W / W - 1) && cycle_counting);
            minstret_carry <= minstret_carry_out;
            retired_once <= retired_once || retired;
            retired_twice <= (retired_twice && phase != '0) || (retired_once && retired);
            if (phase == '1) begin
                counters_valid <= 1'b1;
                cycle_counting <= !cycle_inhibit;
                mcycle_carry <= 1'b0;
                minstret_carry <= retired_once;
                // A retirement in this clock belongs to the next rotation.
                retired_once <= retired;
                retired_twice <= retired_twice;
            end
        end
    end

    // Shift registers without reset, so an FPGA can build them from LUT memory. The
    // sum enters the output bits, and what leaves them or replaces them goes around.
    always_ff @(posedge clk) begin : counter_rotation
        mcycle <= {access && counter_selected && !address[1] ? write_bits : mcycle[W-1:0], mcycle[63:2*W], mcycle_sum};
        minstret <= {access && instret_selected ? write_bits : minstret[W-1:0], minstret[63:2*W], minstret_sum};
    end

    always_comb begin : trap_bits
        cause_bits = place(0, code[0]) | place(1, code[1]) | place(2, code[2]) | place(3, code[3]) |
            place(4, code[4]) | place(31, interrupted);
    end

    always_ff @(posedge clk) begin : cause_rotation
        if (trap_access || (access && mcause_selected)) begin
            mcause <= {trap_access ? cause_bits : write_bits, mcause[31:W]};
        end
    end

    assign mwberr_hold = access && mwberr_selected;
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

    assign mip_hold = access && mip_selected && slot inside {[BEAT_W'(2):BEAT_W'(16 / W + 1)]};

    always_comb begin : machine_shifts
        mstatus_shift = access && mstatus_selected && (at(3) || at(7));
        mie_shift = access && mie_selected && (at(3) || at(7) || at(11) || at(16));
        mie_input = at(16) ? write_bits[16 % W] : write_bits[3 % W];
    end

    always_ff @(posedge clk or negedge n_rst) begin : machine_state
        if (!n_rst) begin
            mstatus_ring <= '0;
            mie_ring <= '0;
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
            if (sleeping ? !wakeup : !requesting && !trapped && !mip_hold) begin
                software_sample <= soft_irq;
                timer_sample <= timer_irq;
                external_sample <= external_irq;
                writeback_sample <= mwberr[0];
            end

            if (boundary) begin
                instret_inhibited <= instret_inhibit;
                if (trapped || (selected && mcause_selected)) begin
                    mcause_valid <= 1'b1;
                end
            end

            if (boundary && trapped) begin
                mstatus_ring <= {mstatus_ring[0], 1'b0};
            end
            else if (boundary && mret) begin
                mstatus_ring <= {1'b1, mstatus_ring[1]};
            end
            else if (mstatus_shift) begin
                mstatus_ring <= {write_bits[3 % W], mstatus_ring[1]};
            end

            if (mie_shift) begin
                mie_ring <= {mie_input, mie_ring[3:1]};
            end

            if (access && inhibit_selected) begin
                if (at(0)) begin
                    cycle_inhibit <= write_bits[0];
                end

                if (at(2)) begin
                    instret_inhibit <= write_bits[2 % W];
                end
            end
        end
    end
endmodule
