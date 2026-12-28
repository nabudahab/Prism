`ifndef DATAPATH_REPORTER_SV
`define DATAPATH_REPORTER_SV

`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "datapath_packets_pkg.vh"
`include "datapath_report_pkg.vh"

// Passive Base retirement observer (datapath_report_pkg.vh). Rising-edge
// wb_advance captures pre-edge EX/MEM metadata for the new MEM/WB packet;
// wb_commit publishes the retiring WB occupant. trap_enter publishes the
// CSR entry and PC redirect after WB drains and discards faulted MEM metadata.
// memory_saved holds the EX/MEM occupant's captured completion until
// exmem_release, so each record carries only its own instruction's accesses.
// Active-low n_rst clears records and restarts order numbering.
module datapath_reporter (
    input logic clk,
    input logic n_rst,
    input logic wb_advance,
    input logic wb_commit,
    input logic trap_enter,
    input logic exmem_release, // EX/MEM's occupant leaves on this edge, by any means
    input logic [31:0] trap_pc,
    input logic [31:0] trap_instruction,
    input logic [31:0] trap_target,
    input logic [31:0] trap_cause,
    input datapath_packets_pkg::pipeline_packet_t exmem,
    input datapath_packets_pkg::pipeline_packet_t memwb,
    // The caller excludes faulted/squashed instructions before WB. These
    // completions are cache responses for EX/MEM's read and write accesses,
    // before external writeback; an AMO completes one of each.
    input logic memory_read_ready,
    input logic memory_write_ready,
    input logic [31:0] memory_result, // Read data; meaningful with memory_read_ready.
    input logic [31:0] memory_write_data, // Written word; meaningful with memory_write_ready.
    input logic [31:0] wb_data,
    // Consumers sample the record after rising-edge updates settle.
    output datapath_report_pkg::retirement_t retired,
    // Classify the WB WFI as terminal under the simulation harness policy;
    // tie low without one.
    input logic terminal_wfi
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    import datapath_report_pkg::*;

    retirement_t memory_saved; // EX/MEM occupant's completion, retained until it leaves.
    retirement_t memory_now; // Saved completion overlaid with the current EX/MEM response.
    retirement_t wb_metadata; // Completion and resolved next-PC fields aligned to the WB occupant.
    logic [63:0] next_order; // Contiguous publication sequence starting at zero after reset.
    logic stopped; // A terminal record suppresses later publication until reset.
    logic [3:0] access_mask; // Touched bytes within the naturally aligned 32-bit word.
    word_t value_mask; // Byte-expanded access_mask for zeroing untouched value lanes.

    // Memory fields describe touched bytes within a naturally aligned 32-bit
    // word. Preserve the original byte address, shift low-packed access data
    // into those lanes, and zero unselected bytes; rd_value is separate and can
    // contain the sign-extended load result. Save completion until its WB transfer.
    always_comb begin
        case (exmem.control.memory.size)
            ACCESS_BYTE: begin
                access_mask = 4'b0001 << exmem.result.alu_out[1:0];
            end

            ACCESS_HALF: begin
                access_mask = 4'b0011 << exmem.result.alu_out[1:0];
            end

            default: begin
                access_mask = 4'b1111;
            end
        endcase
        for (int byte_index = 0; byte_index < 4; byte_index++) begin
            value_mask[8*byte_index +: 8] = {8{access_mask[byte_index]}};
        end
        memory_now = memory_saved;

        // memory_completed marks a captured access, not a finished one. An SC
        // (atomic without a read) sets it and its address on each cycle it
        // occupies EX/MEM, before its write completes and also when it fails
        // and writes nothing. Other accesses set it on their cache response.
        if (exmem.valid && (memory_read_ready || memory_write_ready ||
            (exmem.control.memory.atomic && !exmem.control.memory.read))) begin
            memory_now.memory_completed = 1'b1;
            memory_now.memory_address = exmem.result.alu_out;
        end

        if (exmem.valid && memory_read_ready) begin
            memory_now.read_mask = access_mask;
            memory_now.read_value = (memory_result << (8*exmem.result.alu_out[1:0])) & value_mask;
        end

        if (exmem.valid && memory_write_ready) begin
            memory_now.write_mask = access_mask;
            memory_now.write_value = (memory_write_data << (8*exmem.result.alu_out[1:0])) & value_mask;
        end
    end

    // MEM metadata captures with the WB payload. The prior WB occupant
    // publishes on that same edge, using its own saved completion and target.
    always_ff @(posedge clk or negedge n_rst) begin : observe_commit
        retirement_t entry;
        if (!n_rst) begin
            memory_saved <= '0;
            wb_metadata <= '0;
            retired <= '0;
            next_order <= '0;
            stopped <= 1'b0;
        end
        else begin
            retired <= '0;
            if (wb_commit && memwb.valid && !stopped) begin
                entry = wb_metadata;
                entry.valid = 1'b1;
                entry.order = next_order;
                entry.pc = memwb.instruction.pc;
                entry.instruction = memwb.instruction.encoding.raw;
                entry.rs1_value = memwb.operands.rs1_data;
                entry.rs2_value = memwb.operands.rs2_data;
                entry.rd_write = memwb.control.writeback.write && memwb.registers.rd != '0;
                entry.rd = entry.rd_write ? memwb.registers.rd : 5'd0;
                entry.rd_value = entry.rd_write ? wb_data : 32'd0;
                entry.halt = terminal_wfi;
                retired <= entry;
                next_order <= next_order + 64'd1;
                stopped <= terminal_wfi;
            end
            else if (trap_enter && !stopped) begin
                entry = '0;
                entry.valid = 1'b1;
                entry.order = next_order;
                entry.pc = trap_pc;
                entry.instruction = trap_instruction;
                // An entry without an instruction has no operands.
                if (trap_instruction != '0) begin
                    entry.rs1_value = exmem.operands.rs1_data;
                    entry.rs2_value = exmem.operands.rs2_data;
                end

                entry.pc_after = trap_target;
                entry.trap = 1'b1;
                entry.cause = trap_cause;
                retired <= entry;
                next_order <= next_order + 64'd1;
            end

            // A trap discards the faulted occupant's capture; an advance moves
            // it to WB. Either way, and on any other release, the next
            // occupant starts with no completion.
            if (trap_enter) begin
                memory_saved <= '0;
            end
            else if (wb_advance) begin
                memory_saved <= '0;
                wb_metadata <= memory_now;
                if (exmem.branch.action == BRANCH) begin
                    wb_metadata.pc_after <= exmem.branch.target;
                end
                else begin
                    wb_metadata.pc_after <= exmem.instruction.sequential_pc;
                end
            end
            else if (exmem_release) begin
                memory_saved <= '0;
            end
            else begin
                memory_saved <= memory_now;
            end
        end
    end
endmodule
`endif
