`include "tile_selection.vh"
`include "datapath_report_pkg.vh"
`include "trap_causes_pkg.vh"

// The SoC's tile (tile_synthesis_top.sv) with its retirement records
// (datapath_report_pkg.vh) converted to the RISC-V Formal Interface, so
// riscv-formal can check any core that publishes them. Every rvfi_* output
// carries LANES channels, lane 0 oldest. State uses rising clk and
// asynchronous active-low n_rst; memory ports follow cache_fabric_if.vh.
//
// Records carry operand values without register numbers. This module decodes
// the numbers from the instruction, zero for an operand it does not read.
//
// An interrupt entry retires no instruction, so it produces no RVFI event: the
// order numbers close over it and the next event has rvfi_intr set.
module rvfi_tile #(
    parameter int LANES = `PRISM_RETIREMENT_LANES
) (
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    output logic instruction_read,
    output logic [31:0] instruction_address,
    input logic instruction_wait,
    input logic instruction_error,
    input logic [63:0] instruction_data,
    output logic data_read,
    output logic data_write,
    output logic [31:0] data_address,
    output logic [63:0] data_write_data,
    output logic [7:0] data_mask,
    input logic data_wait,
    input logic data_error,
    input logic [63:0] data_read_data,
    output logic [LANES-1:0] rvfi_valid,
    output logic [LANES-1:0][63:0] rvfi_order,
    output logic [LANES-1:0][31:0] rvfi_insn,
    output logic [LANES-1:0] rvfi_trap,
    output logic [LANES-1:0] rvfi_halt,
    output logic [LANES-1:0] rvfi_intr,
    output logic [LANES-1:0][4:0] rvfi_rs1_addr,
    output logic [LANES-1:0][4:0] rvfi_rs2_addr,
    output logic [LANES-1:0][31:0] rvfi_rs1_rdata,
    output logic [LANES-1:0][31:0] rvfi_rs2_rdata,
    output logic [LANES-1:0][4:0] rvfi_rd_addr,
    output logic [LANES-1:0][31:0] rvfi_rd_wdata,
    output logic [LANES-1:0][31:0] rvfi_pc_rdata,
    output logic [LANES-1:0][31:0] rvfi_pc_wdata,
    output logic [LANES-1:0][31:0] rvfi_mem_addr,
    output logic [LANES-1:0][3:0] rvfi_mem_rmask,
    output logic [LANES-1:0][3:0] rvfi_mem_wmask,
    output logic [LANES-1:0][31:0] rvfi_mem_rdata,
    output logic [LANES-1:0][31:0] rvfi_mem_wdata
);
    localparam logic [4:0] SP = 5'd2;

    datapath_report_pkg::retirement_t [LANES-1:0] retired;

    tile_synthesis_top tile (
        .clk(clk), .n_rst(n_rst),
        .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq),
        .instruction_read(instruction_read), .instruction_address(instruction_address),
        .instruction_wait(instruction_wait), .instruction_error(instruction_error),
        .instruction_data(instruction_data),
        .data_read(data_read), .data_write(data_write), .data_address(data_address),
        .data_write_data(data_write_data), .data_mask(data_mask),
        .data_wait(data_wait), .data_error(data_error), .data_read_data(data_read_data),
        .halted(), .flushed(), .retired(retired)
    );

    // {rs2, rs1} of a 16-bit instruction; zero for a source it does not have.
    function automatic logic [1:0][4:0] compressed_sources(input logic [15:0] parcel);
        logic [4:0] full; // rd/rs1 field of the CR and CI formats
        logic [4:0] high; // three-bit rs1' field, x8 to x15
        logic [4:0] low; // three-bit rs2' field, x8 to x15

        full = parcel[11:7];
        high = {2'b01, parcel[9:7]};
        low = {2'b01, parcel[4:2]};
        case ({parcel[1:0], parcel[15:13]})
            5'b00_000: begin // C.ADDI4SPN
                return {5'd0, SP};
            end

            5'b00_010: begin // C.LW
                return {5'd0, high};
            end

            5'b00_110: begin // C.SW
                return {low, high};
            end

            5'b01_000: begin // C.ADDI
                return {5'd0, full};
            end

            5'b01_011: begin // C.ADDI16SP; C.LUI has no source
                return {5'd0, full == SP ? SP : 5'd0};
            end

            5'b01_100: begin // C.SRLI, C.SRAI, C.ANDI; register pairs with bits 11:10 set
                return {parcel[11:10] == 2'b11 ? low : 5'd0, high};
            end

            5'b01_110, 5'b01_111: begin // C.BEQZ, C.BNEZ
                return {5'd0, high};
            end

            5'b10_000: begin // C.SLLI
                return {5'd0, full};
            end

            5'b10_010: begin // C.LWSP
                return {5'd0, SP};
            end

            5'b10_100: begin // C.JR, C.MV, C.JALR, C.ADD
                return {parcel[6:2], !parcel[12] && parcel[6:2] != 5'd0 ? 5'd0 : full};
            end

            5'b10_110: begin // C.SWSP
                return {parcel[6:2], SP};
            end

            default: begin
                return '0;
            end
        endcase
    endfunction

    // {rs2, rs1} of a 32-bit instruction; zero for a source it does not have.
    function automatic logic [1:0][4:0] sources(input logic [31:0] instruction);
        logic reads_rs1;
        logic reads_rs2;

        case (instruction[6:2])
            5'b00000, 5'b00100, 5'b11001: begin // LOAD, OP-IMM, JALR
                reads_rs1 = 1'b1;
                reads_rs2 = 1'b0;
            end

            5'b01000, 5'b01100, 5'b11000: begin // STORE, OP, BRANCH
                reads_rs1 = 1'b1;
                reads_rs2 = 1'b1;
            end

            5'b01011: begin // AMO; LR has no rs2
                reads_rs1 = 1'b1;
                reads_rs2 = instruction[31:27] != 5'b00010;
            end

            5'b11100: begin // SYSTEM; CSRRW, CSRRS and CSRRC read rs1
                reads_rs1 = !instruction[14] && instruction[13:12] != 2'b00;
                reads_rs2 = 1'b0;
            end

            default: begin
                reads_rs1 = 1'b0;
                reads_rs2 = 1'b0;
            end
        endcase
        return {reads_rs2 ? instruction[24:20] : 5'd0, reads_rs1 ? instruction[19:15] : 5'd0};
    endfunction

    logic interrupted; // an interrupt entry precedes the next event
    logic next_interrupted;
    logic [63:0] skipped; // interrupt entries so far
    logic [63:0] next_skipped;

    always_comb begin : convert
        next_interrupted = interrupted;
        next_skipped = skipped;
        for (int lane = 0; lane < LANES; lane++) begin
            logic interrupt_entry;
            logic [1:0][4:0] source;

            interrupt_entry = retired[lane].trap && retired[lane].cause[31];
            source = retired[lane].instruction[1:0] == 2'b11 ? sources(retired[lane].instruction) :
                compressed_sources(retired[lane].instruction[15:0]);
            // An encoding the core rejects names no operands, nor does the zero
            // of a trap without an instruction.
            if (retired[lane].trap && (retired[lane].cause == trap_causes_pkg::ILLEGAL_INSTRUCTION ||
                    retired[lane].instruction == '0)) begin
                source = '0;
            end

            rvfi_valid[lane] = retired[lane].valid && !interrupt_entry;
            rvfi_order[lane] = retired[lane].order - next_skipped;
            rvfi_insn[lane] = retired[lane].instruction;
            rvfi_trap[lane] = retired[lane].trap;
            rvfi_halt[lane] = retired[lane].halt;
            rvfi_intr[lane] = next_interrupted;
            rvfi_rs1_addr[lane] = source[0];
            rvfi_rs2_addr[lane] = source[1];
            rvfi_rs1_rdata[lane] = source[0] == 5'd0 ? 32'd0 : retired[lane].rs1_value;
            rvfi_rs2_rdata[lane] = source[1] == 5'd0 ? 32'd0 : retired[lane].rs2_value;
            rvfi_rd_addr[lane] = retired[lane].rd;
            rvfi_rd_wdata[lane] = retired[lane].rd_value;
            rvfi_pc_rdata[lane] = retired[lane].pc;
            rvfi_pc_wdata[lane] = retired[lane].pc_after;
            // RISCV_FORMAL_ALIGNED_MEM: masks and data are relative to the word.
            rvfi_mem_addr[lane] = {retired[lane].memory_address[31:2], 2'b00};
            rvfi_mem_rmask[lane] = retired[lane].read_mask;
            rvfi_mem_wmask[lane] = retired[lane].write_mask;
            rvfi_mem_rdata[lane] = retired[lane].read_value;
            rvfi_mem_wdata[lane] = retired[lane].write_value;

            if (retired[lane].valid) begin
                next_interrupted = interrupt_entry;
                next_skipped = next_skipped + 64'(interrupt_entry);
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            interrupted <= 1'b0;
            skipped <= '0;
        end
        else begin
            interrupted <= next_interrupted;
            skipped <= next_skipped;
        end
    end
endmodule
