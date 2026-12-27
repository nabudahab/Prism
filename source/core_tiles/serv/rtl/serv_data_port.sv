`include "core_memory_pkg.vh"
`include "dcache_if.vh"

// Data channel of serv_hart.sv to the hart side of dcache_if.vh. The hart places a
// byte or halfword in the byte lanes of select, and dcache_if.vh in the low bits,
// so this module moves it. Each access spends its first cycle on the probe that
// dcache_if.vh requires. fence requests a clean; cleaned is high from its end
// until fence falls. State uses clk and asynchronous active-low n_rst.
//
// DIRECT = 1 serves uncached_data.sv with the same parameter, which takes lanes and
// needs no probe: the port then forwards the hart's request and data.
module serv_data_port #(
    parameter bit DIRECT = 1'b0
)(
    input logic clk,
    input logic n_rst,
    input logic read,
    input logic write,
    input logic fence,
    input logic [31:0] address, // word-aligned
    input logic [3:0] select,
    input logic [31:0] write_data, // in the lanes of select
    output logic ready, // completes a read or write
    output logic error, // meaningful with ready
    output logic [31:0] read_data, // in the lanes of select, meaningful with ready
    output logic cleaned,
    input logic halted,
    dcache_if.hart data
);
    import core_memory_pkg::*;

    logic prepared; // The cache has taken the probe of the held access, or needs none.
    logic [1:0] offset; // of the lowest selected lane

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

    assign data.address = {address[31:2], offset};
    assign data.write_data = DIRECT ? write_data : write_data >> (8 * offset);
    assign data.probe_accept = (read || write) && !prepared;
    assign data.probe_address = data.address;
    assign data.probe_size = data.size;
    assign data.read_enable = read && prepared;
    assign data.write_enable = write && prepared;
    assign data.halt = halted;
    assign data.lock = 1'b0;
    assign data.defer_ready = 1'b0;
    assign data.access_id = 1'b0;
    assign data.next_enable = 1'b0;
    assign data.next_write = 1'b0;
    assign data.next_address = '0;
    assign data.next_size = ACCESS_WORD;
    assign data.next_write_data = '0;
    assign ready = prepared && (data.hit || data.access_fault);
    assign error = data.access_fault;
    assign read_data = DIRECT ? data.read_data : data.read_data << (8 * offset);

    if (DIRECT) begin : direct
        assign prepared = 1'b1;
        assign data.clean = fence;
        assign cleaned = data.clean_done;
    end
    else begin : probed
        assign data.clean = fence && !cleaned;

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                prepared <= 1'b0;
                cleaned <= 1'b0;
            end
            else begin
                prepared <= (read || write) && !ready;
                cleaned <= fence && (cleaned || data.clean_done);
            end
        end
    end
endmodule
