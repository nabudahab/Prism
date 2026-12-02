`ifndef MEMORY_PORT_IF_VH
`define MEMORY_PORT_IF_VH
`include "memory_bus_pkg.vh"
`include "riscv_pkg.vh"

// Blocking, in-order 64-bit port with one outstanding beat. Requester and
// target share clk and an asynchronous active-low reset outside this interface.
// The requester drives valid, operation, address, byte_enable and write_data.
// Keep all fields stable until the rising clk edge with valid && complete.
// Address is an 8-byte-aligned byte address. Byte b at address+b uses
// byte_enable[b] and data[8*b +: 8] for reads and writes.
// The target drives complete, error and read_data. Sample error at completion
// and use read_data on a successful read or fetch. Each completion ends one
// beat, including consecutive requests with identical fields.
// During reset the requester holds valid low. Reset may discard a response
// after a target side effect. Forward progress requires target completion.
interface memory_port_if;
    import memory_bus_pkg::*;
    import riscv_pkg::*;

    logic valid;
    memory_operation_t operation;
    word_t address;
    byte_mask_t byte_enable;
    beat_t write_data;
    logic complete;
    logic error;
    beat_t read_data;

    modport requester (
        output valid, operation, address, byte_enable, write_data,
        input complete, error, read_data
    );

    modport target (
        input valid, operation, address, byte_enable, write_data,
        output complete, error, read_data
    );
endinterface
`endif
