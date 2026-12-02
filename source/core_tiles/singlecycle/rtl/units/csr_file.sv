`include "csr_file_if.vh"
`include "core_uarch_pkg.vh"

// Machine CSR state on posedge clk with asynchronous active-low n_rst.
// The datapath suppresses commit/retired on traps. HART_ID supplies mhartid;
// software counter writes replace the same edge's increment.
// MWBERR (0x7c0) records D-cache write-back failures: [31:2] LINE, the first
// lost line's address; [1] OVERFLOW, another line was lost while VALID was
// set; [0] VALID, raises mip bit 16 (IRQ_WRITEBACK_ERROR). Writing 0 clears
// VALID or OVERFLOW; writing 1 and writes to LINE have no effect.
module csr_file #(
    parameter logic [31:0] HART_ID = 0
)(
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    input logic writeback_failed, // one-cycle pulse per lost D-cache line
    input logic [31:0] writeback_failed_line, // that line's byte address
    csr_file_if.rf csrfif
);
    import riscv_pkg::*;
    import core_uarch_pkg::PC_ZERO_BITS;
    typedef struct packed {
        word_t mstatus;
        word_t mie;
        word_t mtvec;
        word_t mscratch;
        word_t mepc;
        word_t mcause;
        word_t mtval;
        word_t mcountinhibit;
        word_t mwberr;
        logic [63:0] mcycle;
        logic [63:0] minstret;
    } machine_state_t;
    machine_state_t state;
    machine_state_t next_state;
    word_t mip;
    word_t write_value;
    logic write_enable;
    // MSIP bit 3, MTIP bit 7, MEIP bit 11 and MWBERR.VALID at bit 16.
    assign mip = (soft_irq ? 32'h8 : 0) | (timer_irq ? 32'h80 : 0) | (external_irq ? 32'h800 : 0) |
        (state.mwberr[0] ? 32'h10000 : 0);
    assign csrfif.pending = mip & state.mie;
    assign csrfif.mepc = state.mepc;
    assign csrfif.mtvec = state.mtvec;
    assign csrfif.mstatus = state.mstatus;
    assign csrfif.mie = state.mie;

    // Read addresses select architectural state, counter aliases or fixed
    // WARL values. An absent address sets exists low for the caller to trap.
    always_comb begin : read_mux
        csrfif.exists = 1;
        csrfif.read_data = 0;
        case (csrfif.address)
            12'h300: begin // mstatus
                csrfif.read_data = state.mstatus;
            end

            12'h301: begin // misa
                csrfif.read_data = {2'b01, 4'b0, core_uarch_pkg::ISA_EXTENSIONS};
            end

            12'h304: begin // mie
                csrfif.read_data = state.mie;
            end

            12'h305: begin // mtvec
                csrfif.read_data = state.mtvec;
            end

            // mcounteren, mstatush, menvcfg, menvcfgh
            12'h306, 12'h310, 12'h30a, 12'h31a: begin
                csrfif.read_data = 0;
            end

            12'h320: begin // mcountinhibit
                csrfif.read_data = state.mcountinhibit;
            end

            12'h340: begin // mscratch
                csrfif.read_data = state.mscratch;
            end

            12'h341: begin // mepc
                csrfif.read_data = state.mepc;
            end

            12'h342: begin // mcause
                csrfif.read_data = state.mcause;
            end

            12'h343: begin // mtval
                csrfif.read_data = state.mtval;
            end

            12'h344: begin // mip
                csrfif.read_data = mip;
            end

            12'h7c0: begin // mwberr
                csrfif.read_data = state.mwberr;
            end

            12'hb00, 12'hc00: begin // mcycle, cycle
                csrfif.read_data = state.mcycle[31:0];
            end

            12'hb80, 12'hc80: begin // mcycleh, cycleh
                csrfif.read_data = state.mcycle[63:32];
            end

            12'hb02, 12'hc02: begin // minstret, instret
                csrfif.read_data = state.minstret[31:0];
            end

            12'hb82, 12'hc82: begin // minstreth, instreth
                csrfif.read_data = state.minstret[63:32];
            end

            // mvendorid, marchid, mimpid, mconfigptr
            12'hf11, 12'hf12, 12'hf13, 12'hf15: begin
                csrfif.read_data = 0;
            end

            12'hf14: begin // mhartid
                csrfif.read_data = HART_ID;
            end

            default: begin
                csrfif.exists = 0;
            end
        endcase
    end

    // CSRRW always requests a write; CSRRS/CSRRC request one only when the
    // encoded source is nonzero, including immediate forms.
    always_comb begin : write_mux
        write_enable = 0;
        write_value = csrfif.operand;
        case (csrfif.operation)
            1, 5: begin // CSRRW, CSRRWI
                write_enable = 1;
            end

            2, 6: begin // CSRRS, CSRRSI
                write_enable = csrfif.operand_nonzero;
                write_value = csrfif.read_data | csrfif.operand;
            end

            3, 7: begin // CSRRC, CSRRCI
                write_enable = csrfif.operand_nonzero;
                write_value = csrfif.read_data & ~csrfif.operand;
            end

            default: begin
                ;
            end
        endcase
        // Addresses with [11:10] = 2'b11 are read-only.
        csrfif.write_illegal = !csrfif.exists || (write_enable && csrfif.address[11:10] == 2'b11);
    end

    // Priority for overlapping fields: increments, then software writes,
    // then MRET, then trap entry. The caller controls which events may coexist.
    always_comb begin : csr_updates
        next_state = state;
        if (!state.mcountinhibit[0]) begin
            next_state.mcycle = state.mcycle + 1;
        end

        if (csrfif.retired && !state.mcountinhibit[2]) begin
            next_state.minstret = state.minstret + 1;
        end

        if (csrfif.commit && write_enable) begin
            case (csrfif.address)
                // MPP reads 2'b11 (bits 12:11, 0x1800); only MIE (bit 3)
                // and MPIE (bit 7) are writable.
                12'h300: begin
                    next_state.mstatus = 32'h1800 | (write_value & 32'h88);
                end

                // MSIE 3, MTIE 7, MEIE 11 and the write-back error enable 16.
                12'h304: begin
                    next_state.mie = write_value & 32'h10888;
                end

                // MODE 1 (vectored) is kept; any other MODE becomes direct.
                12'h305: begin
                    next_state.mtvec = {write_value[31:2], 1'b0, write_value[1:0] == 1};
                end

                12'h320: begin // CY (bit 0) and IR (bit 2)
                    next_state.mcountinhibit = write_value & 5;
                end

                12'h340: begin // mscratch
                    next_state.mscratch = write_value;
                end

                12'h341: begin // mepc, instruction-aligned: 2 bytes with C, else 4
                    next_state.mepc = {write_value[31:PC_ZERO_BITS], PC_ZERO_BITS'(0)};
                end

                12'h342: begin // mcause
                    next_state.mcause = write_value;
                end

                12'h343: begin // mtval
                    next_state.mtval = write_value;
                end

                12'h7c0: begin // mwberr
                    next_state.mwberr[1:0] = state.mwberr[1:0] & write_value[1:0];
                end

                12'hb00: begin // mcycle
                    next_state.mcycle = {state.mcycle[63:32],write_value};
                end

                12'hb80: begin // mcycleh
                    next_state.mcycle = {write_value,state.mcycle[31:0]};
                end

                12'hb02: begin // minstret
                    next_state.minstret = {state.minstret[63:32],write_value};
                end

                12'hb82: begin // minstreth
                    next_state.minstret = {write_value,state.minstret[31:0]};
                end

                default: begin
                    ; // WARL constants and hardware-controlled MIP ignore writes.
                end
            endcase
        end

        // A lost line is recorded after software writes, so a failure on the
        // edge that software clears VALID still raises a new record.
        if (writeback_failed) begin
            if (next_state.mwberr[0]) begin
                next_state.mwberr[1] = 1'b1;
            end
            else begin
                next_state.mwberr = {writeback_failed_line[31:2], 2'b01};
            end
        end

        // MRET restores MIE from MPIE and sets MPIE (0x80); MPP stays M (0x1800).
        if (csrfif.mret) begin
            next_state.mstatus = 32'h1880 | (state.mstatus[7] ? 32'h8 : 0);
        end

        // Trap entry saves the boundary PC/cause/value, moves MIE to MPIE
        // and clears MIE; the datapath redirects to mtvec on the same edge.
        if (csrfif.trap_enter) begin
            next_state.mepc = {csrfif.trap_pc[31:PC_ZERO_BITS], PC_ZERO_BITS'(0)};
            next_state.mcause = csrfif.trap_cause;
            next_state.mtval = csrfif.trap_value;
            next_state.mstatus = 32'h1800 | (state.mstatus[3] ? 32'h80 : 0);
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= '0;
            state.mstatus <= 32'h1800;
        end
        else begin
            state <= next_state;
        end
    end
endmodule
