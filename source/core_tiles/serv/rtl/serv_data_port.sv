`include "core_memory_pkg.vh"
`include "dcache_if.vh"

// SERV data bus to the hart side of dcache_if.vh. SERV raises cyc with a stable
// word address, byte-lane select and lane-placed write data, holds them until ack
// and drops cyc on the following edge. Each access spends its first cycle on the
// probe that dcache_if.vh requires. ack also completes a faulting access; fault
// qualifies it. The caller drives the clean and halt requests of data.
module serv_data_port (
    input logic clk,
    input logic n_rst,
    input logic cyc,
    input logic we,
    input logic [31:0] address, // word-aligned
    input logic [3:0] select,
    input logic [31:0] write_data, // in the lanes of select
    output logic ack,
    output logic fault, // meaningful with ack
    output logic [31:0] read_data, // in the lanes of select, meaningful with ack
    output logic [31:0] byte_address, // address of the lowest selected lane
    dcache_if.hart data
);
    import core_memory_pkg::*;

    logic prepared; // The cache has taken the probe of the held access.
    logic [1:0] offset;

    always_comb begin
        casez (select)
            4'b???1: begin
                offset = 2'd0;
            end

            4'b??10: begin
                offset = 2'd1;
            end

            4'b?100: begin
                offset = 2'd2;
            end

            default: begin
                offset = 2'd3;
            end
        endcase
        case (select)
            4'b1111: begin
                data.size = ACCESS_WORD;
            end

            4'b0011, 4'b1100: begin
                data.size = ACCESS_HALF;
            end

            default: begin
                data.size = ACCESS_BYTE;
            end
        endcase
    end

    assign byte_address = {address[31:2], offset};
    assign data.address = byte_address;
    assign data.write_data = write_data >> (8 * offset);
    assign data.probe_accept = cyc && !prepared;
    assign data.probe_address = byte_address;
    assign data.probe_size = data.size;
    assign data.read_enable = cyc && prepared && !we;
    assign data.write_enable = cyc && prepared && we;
    assign data.lock = 1'b0;
    assign data.defer_ready = 1'b0;
    assign data.access_id = 1'b0;
    assign data.next_enable = 1'b0;
    assign data.next_write = 1'b0;
    assign data.next_address = '0;
    assign data.next_size = ACCESS_WORD;
    assign data.next_write_data = '0;
    assign ack = cyc && prepared && (data.hit || data.access_fault);
    assign fault = data.access_fault;
    assign read_data = data.read_data << (8 * offset);

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            prepared <= 1'b0;
        end
        else begin
            prepared <= cyc && !ack;
        end
    end
endmodule
