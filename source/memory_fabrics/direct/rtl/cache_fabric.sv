`include "memory_bus_pkg.vh"

`include "cache_fabric_if.vh"
`include "memory_port_if.vh"

// Single-tile arbiter from cache_fabric_if.vh to memory_port_if.vh. Data has
// priority when idle; the selected channel holds ownership through completion.
// Selection reaches the target before the first capture edge. clk and
// asynchronous active-low n_rst serve both interfaces. Requesters clear their
// enables with this shared reset (cache_fabric_if.vh).
module cache_fabric (
    input logic clk,
    input logic n_rst,
    cache_fabric_if.fabric cache_bus,
    memory_port_if.requester ramif
);
    import memory_bus_pkg::*;
    logic pending;
    logic selected_data;
    logic data_active;
    logic data_owner;
    logic complete;

    assign data_active = cache_bus.data_read || cache_bus.data_write;
    assign data_owner = pending ? selected_data : data_active;
    assign complete = ramif.valid && ramif.complete;

    // The grant is captured alongside the target command, so holding ownership
    // adds no request stage. Each channel holds its own fields while waiting.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            pending <= 1'b0;
            selected_data <= 1'b0;
        end
        else if (complete) begin
            pending <= 1'b0;
        end
        else if (ramif.valid) begin
            pending <= 1'b1;
            selected_data <= data_owner;
        end
    end

    assign ramif.valid = data_owner ? data_active : cache_bus.instruction_read;
    assign ramif.operation = data_owner ?
        (cache_bus.data_write ? MEMORY_WRITE : MEMORY_READ) : MEMORY_FETCH;
    assign ramif.address = data_owner ? cache_bus.data_address : cache_bus.instruction_address;
    assign ramif.write_data = data_owner ? cache_bus.data_write_data : '0;
    assign ramif.byte_enable = data_owner ? cache_bus.data_mask : 8'hff;

    assign cache_bus.data_read_data = ramif.read_data;
    assign cache_bus.instruction_data = ramif.read_data;

    // Only the channel that owns the beat observes completion.
    assign cache_bus.data_error = data_owner && complete && ramif.error;
    assign cache_bus.data_wait = !(data_owner && complete);
    assign cache_bus.instruction_error = !data_owner && cache_bus.instruction_read && complete && ramif.error;
    assign cache_bus.instruction_wait = !(!data_owner && cache_bus.instruction_read && complete);
endmodule
