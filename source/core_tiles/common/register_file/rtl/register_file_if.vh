`ifndef PRISM_REGISTER_FILE_IF_VH
`define PRISM_REGISTER_FILE_IF_VH

// The caller drives read_address and the write address, data and enable.
// The file returns each read combinationally. An out-of-range read reports
// read_invalid and returns zero. An enabled out-of-range write reports
// write_invalid and leaves storage alone. A write to a constant is ignored.
// Hold each enabled write through the rising clk edge. Writes to distinct
// writable addresses complete together. The highest port number wins when
// enabled writes share an address. Each edge accepts a fresh set of writes.
// Reads see stored data before the edge. With FORWARD_WRITES, a matching
// read sees the winning write data before the edge instead. Use this only
// when the concurrent write does not depend on the forwarded read.
// RESET_MODE="async" clears writable registers when n_rst asserts low.
// RESET_MODE="sync" clears them on a rising clk edge with n_rst low.
// Both clear modes block writes and forwarding while n_rst is low.
// Set WRITE_ENABLE_LOW_IN_RESET only if the caller holds every write_enable
// low throughout reset. Forwarding then needs no separate reset gate.
// With RESET_MODE="none", writable registers start at configuration zero
// and operate independently of n_rst. All modes preserve constant values.
interface register_file_if #(
    parameter int REGISTER_COUNT = 32,
    parameter int DATA_WIDTH = 32,
    parameter int READ_PORTS = 2,
    parameter int WRITE_PORTS = 1,
    parameter int ADDRESS_WIDTH = REGISTER_COUNT > 1 ? $clog2(REGISTER_COUNT) : 1
);
    logic [READ_PORTS-1:0][ADDRESS_WIDTH-1:0] read_address;
    logic [READ_PORTS-1:0][DATA_WIDTH-1:0] read_data;
    logic [READ_PORTS-1:0] read_invalid;
    logic [WRITE_PORTS-1:0][ADDRESS_WIDTH-1:0] write_address;
    logic [WRITE_PORTS-1:0][DATA_WIDTH-1:0] write_data;
    logic [WRITE_PORTS-1:0] write_enable;
    logic [WRITE_PORTS-1:0] write_invalid;

    modport file (
        input read_address, write_address, write_data, write_enable,
        output read_data, read_invalid, write_invalid
    );

    modport client (
        output read_address, write_address, write_data, write_enable,
        input read_data, read_invalid, write_invalid
    );
endinterface

`endif
