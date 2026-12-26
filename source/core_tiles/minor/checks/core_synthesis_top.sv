`include "memory_map_pkg.vh"
`include "core_uarch_pkg.vh"
`include "memory_bus_pkg.vh"
`include "icache_if.vh"
`include "dcache_if.vh"
`include "datapath_report_if.vh"

// Flat-port adapter for the Minor datapath's private I/D interfaces; clk and
// asynchronous active-low n_rst pass through without added handshake latency.
// Used by make synth configs/minor.toml BOUNDARY=core. instruction_beat is the
// whole 8-byte beat that holds instruction_address (icache_if.vh read_beat).
// retired carries RETIREMENT_LANES records, lane 0 in the low bits.
module core_synthesis_top (
    input  logic clk,
    input  logic n_rst,
    input  logic soft_irq,
    input  logic timer_irq,
    input  logic external_irq,
    output logic instruction_read,
    output logic instruction_invalidate,
    input  logic instruction_invalidate_done,
    output logic [31:0] instruction_address,
    input  logic instruction_hit,
    input  logic instruction_fault,
    input  logic [memory_bus_pkg::BEAT_W-1:0] instruction_beat,
    output logic data_read,
    output logic data_write,
    output logic data_lock,
    input  logic data_lock_wait,
    input  logic data_snooped,
    input  logic [31:0] data_snooped_address,
    output logic data_halt,
    output logic data_clean,
    input  logic data_clean_done,
    output logic data_probe_accept,
    output logic [31:0] data_probe_address,
    output logic [$bits(core_uarch_pkg::access_size_t)-1:0] data_probe_size,
    output logic [31:0] data_address,
    output logic [31:0] data_write_data,
    output logic [$bits(core_uarch_pkg::access_size_t)-1:0] data_size,
    input  logic data_hit,
    input  logic [31:0] data_read_data,
    input  logic data_fault,
    input  logic data_flushed,
    input  logic data_writeback_failed,
    input  logic [31:0] data_writeback_failed_line,
    output logic [core_uarch_pkg::RETIREMENT_LANES*$bits(datapath_report_pkg::retirement_t)-1:0] retired
);
    icache_if fetch();
    dcache_if data();
    datapath_report_if #(.LANES(core_uarch_pkg::RETIREMENT_LANES)) report();
    datapath #(
        .RESET_PC(memory_map_pkg::RAM_BASE)
    ) core (
        .clk(clk),
        .n_rst(n_rst),
        .icache(fetch),
        .dcache(data),
        .report(report),
        .soft_irq(soft_irq),
        .timer_irq(timer_irq),
        .external_irq(external_irq)
    );
    assign retired = report.retired;
    assign instruction_read = fetch.read_enable;
    assign instruction_invalidate = fetch.invalidate;
    assign fetch.invalidate_done = instruction_invalidate_done;
    assign instruction_address = fetch.address;
    assign fetch.hit = instruction_hit;
    assign fetch.access_fault = instruction_fault;
    assign fetch.read_beat = instruction_beat;
    assign fetch.read_data = instruction_address[2] ? instruction_beat[63:32] : instruction_beat[31:0];
    assign data_read = data.read_enable;
    assign data_write = data.write_enable;
    assign data_lock = data.lock;
    assign data.lock_wait = data_lock_wait;
    assign data.snooped = data_snooped;
    assign data.snooped_address = data_snooped_address;
    assign data_halt = data.halt;
    assign data_clean = data.clean;
    assign data.clean_done = data_clean_done;
    assign data_probe_accept = data.probe_accept;
    assign data_probe_address = data.probe_address;
    assign data_probe_size = data.probe_size;
    assign data_address = data.address;
    assign data_write_data = data.write_data;
    assign data_size = data.size;
    assign data.hit = data_hit;
    assign data.read_data = data_read_data;
    assign data.access_fault = data_fault;
    assign data.flushed = data_flushed;
    assign data.writeback_failed = data_writeback_failed;
    assign data.writeback_failed_line = data_writeback_failed_line;

    // This boundary has blocking responses: no miss is deferred, and the queued
    // data access takes the primary port after the current one completes.
    // Synthesis removes the core's deferred-miss and paired-access logic.
    assign fetch.deferred = 1'b0;
    assign fetch.completion = 1'b0;
    assign fetch.completion_fault = 1'b0;
    assign fetch.completion_beat = '0;
    assign data.deferred = 1'b0;
    assign data.completion = 1'b0;
    assign data.completion_id = '0;
    assign data.completion_fault = 1'b0;
    assign data.completion_data = '0;
    assign data.next_hit = 1'b0;
    assign data.next_deferred = 1'b0;
    assign data.next_read_data = '0;
endmodule
