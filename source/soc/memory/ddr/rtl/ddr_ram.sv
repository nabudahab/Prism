`include "memory_port_if.vh"

// Maps the router's RAM-relative byte offsets to a board controller on the
// same clock. The controller accepts one held beat through mem_complete.
// mem_n_rst cancels its response; an issued write can still reach storage.
module ddr_ram (
    input logic n_rst,
    memory_port_if.target ramif,
    output logic mem_n_rst,
    output logic mem_valid,
    output logic mem_write,
    output logic [31:0] mem_address,
    output logic [7:0] mem_byte_enable,
    output logic [63:0] mem_write_data,
    input logic mem_complete,
    input logic mem_error,
    input logic [63:0] mem_read_data
);
    import memory_bus_pkg::*;
    logic legal;

    assign legal = ramif.operation inside {MEMORY_READ, MEMORY_FETCH, MEMORY_WRITE};
    assign mem_n_rst = n_rst;
    assign mem_valid = n_rst && ramif.valid && legal;
    assign mem_write = ramif.operation == MEMORY_WRITE;
    assign mem_address = ramif.address;
    assign mem_byte_enable = ramif.byte_enable;
    assign mem_write_data = ramif.write_data;
    assign ramif.complete = n_rst && ramif.valid && (!legal || mem_complete);
    assign ramif.error = ramif.complete && (!legal || mem_error);
    assign ramif.read_data = mem_read_data;
endmodule
