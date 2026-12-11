`include "coherent_bus_if.vh"
`timescale 1ns/1ps

`include "ahb5_pkg.vh"
`include "cache_fabric_if.vh"

// Core-scope gate-level bench for Hazard3: core_synthesis_top (RTL, or the
// netlist that replaces it) with the selected caches behind the AHB phase adapters as
// in core_tile, gate_level_memory behind them and interrupts held low.
// +IMAGE supplies the RAM program at RAM_BASE.
// Inactive AHB payload fields trace as zero. Read data reaches the core as zero
// except when a read completes without an error.
// Compares active AHB phases, status and final backing RAM with the netlist.
// Run: make gls verification/configs/hazard3.toml BOUNDARY=core NETLIST=routed PLATFORM=nexys_video
module core_synthesis_top_tb;
    localparam int REQUEST_W = $bits(ahb5_pkg::ahb_request_t);

    logic clk;
    logic peripheral_clk;
    logic n_rst;
    real input_delay_ns;
    logic window_done;
    string dump_path;

    logic [REQUEST_W-1:0] instruction;
    logic [REQUEST_W-1:0] data;
    ahb5_pkg::ahb_response_t instruction_response;
    ahb5_pkg::ahb_response_t data_response;
    ahb5_pkg::ahb_response_t instruction_response_now;
    ahb5_pkg::ahb_response_t data_response_now;
    real response_delay_ns;
    ahb5_pkg::ahb_request_t instruction_request;
    ahb5_pkg::ahb_request_t data_request;
    logic instruction_write_phase;
    logic data_write_phase;
    logic instruction_read_phase;
    logic data_read_phase;
    logic fault;
    logic halted;
    logic flushed;
    logic cache_flushed;
    logic fence_i_vld;
    logic fence_d_vld;
    logic fence_rdy;
    logic fence_rdy_now;
    cache_fabric_if bus();
    coherent_bus_if coherent();
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;

    logic instruction_read;
    logic [31:0] instruction_address;
    logic data_read;
    logic data_write;
    logic [31:0] data_address;
    logic [63:0] data_write_data;
    logic [7:0] data_mask;
    logic instruction_wait;
    logic instruction_error;
    logic [63:0] instruction_data;
    logic data_wait;
    logic data_error;
    logic [63:0] data_read_data;

    logic instruction_wait_q;
    logic instruction_error_q;
    logic [63:0] instruction_data_q;
    logic data_wait_q;
    logic data_error_q;
    logic [63:0] data_read_data_q;

    assign instruction_request = ahb5_pkg::ahb_request_t'(instruction);
    assign data_request = ahb5_pkg::ahb_request_t'(data);

    // HWDATA belongs to the accepted write's data phase, including wait states.
    // HREADY completes that phase and accepts the next address on the same edge.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            instruction_write_phase <= 1'b0;
            data_write_phase <= 1'b0;
            instruction_read_phase <= 1'b0;
            data_read_phase <= 1'b0;
        end
        else begin
            if (instruction_response.hready) begin
                instruction_write_phase <= instruction_request.htrans[1] && instruction_request.hwrite;
                instruction_read_phase <= instruction_request.htrans[1] && !instruction_request.hwrite;
            end
            if (data_response.hready) begin
                data_write_phase <= data_request.htrans[1] && data_request.hwrite;
                data_read_phase <= data_request.htrans[1] && !data_request.hwrite;
            end
        end
    end

    // HTRANS and lock state remain visible; address/control fields are meaningful
    // in NONSEQ/SEQ phases.
    function automatic ahb5_pkg::ahb_request_t trace_request(
        input ahb5_pkg::ahb_request_t request,
        input logic write_phase
    );
        ahb5_pkg::ahb_request_t observed;
        logic address_active;

        address_active = request.htrans[1];
        observed = request;
        observed.haddr = address_active ? request.haddr : 32'b0;
        observed.hsize = address_active ? request.hsize : 3'b0;
        observed.hburst = address_active ? request.hburst : 3'b0;
        observed.hprot = address_active ? request.hprot : 4'b0;
        observed.hmaster = address_active ? request.hmaster : 8'b0;
        observed.hwrite = address_active ? request.hwrite : 1'b0;
        observed.hexcl = address_active ? request.hexcl : 1'b0;
        observed.hwdata = write_phase ? request.hwdata : 32'b0;
        return observed;
    endfunction

    // HRDATA is meaningful only when a read data phase completes without an
    // error. A cache returns unknown data before its first fill. Gate-level
    // primitives can turn an unused unknown bit into an unknown control.
    function automatic ahb5_pkg::ahb_response_t known_response(
        input ahb5_pkg::ahb_response_t response,
        input logic read_phase
    );
        ahb5_pkg::ahb_response_t known;
        logic read_completes;

        read_completes = read_phase && response.hready && !response.hresp;
        known = response;
        known.hrdata = read_completes ? response.hrdata : 32'b0;
        return known;
    endfunction

    core_synthesis_top dut (
        .clk(clk),
        .n_rst(n_rst),
        .irq('0),
        .soft_irq(1'b0),
        .timer_irq(1'b0),
        .instruction(instruction),
        .data(data),
        .instruction_response(instruction_response),
        .data_response(data_response),
        .fence_i_vld(fence_i_vld), .fence_d_vld(fence_d_vld), .fence_rdy(fence_rdy),
        .fault(fault),
        .halted(halted),
        .flushed(flushed)
    );

    cache_adapter #(.HOLD_CYCLES(core_uarch_pkg::EXCLUSIVE_HOLD_CYCLES)) caches (
        .clk(clk), .n_rst(n_rst), .instruction(instruction_request), .data(data_request),
        .instruction_response(instruction_response_now), .data_response(data_response_now),
        .fence_i_vld(fence_i_vld), .fence_d_vld(fence_d_vld),
        .fence_rdy(fence_rdy_now), .halted(halted), .flushed(cache_flushed), .cache_bus(bus), .coherent(coherent)
    );
    assign instruction_read = bus.instruction_read;
    assign instruction_address = bus.instruction_address;
    assign data_read = bus.data_read;
    assign data_write = bus.data_write;
    assign data_address = bus.data_address;
    assign data_write_data = bus.data_write_data;
    assign data_mask = bus.data_mask;
    assign bus.instruction_wait = instruction_wait;
    assign bus.instruction_error = instruction_error;
    assign bus.instruction_data = instruction_data;
    assign bus.data_wait = data_wait;
    assign bus.data_error = data_error;
    assign bus.data_read_data = data_read_data;

    // Adapter responses depend on the current AHB request in the same cycle
    // (the manifest's same_cycle boundary); they reach the core
    // response_delay_ns after they change.
    gate_level_delay #(.WIDTH(2 * $bits(ahb5_pkg::ahb_response_t) + 1)) adapter_responses (
        .delay_ns(response_delay_ns),
        .d({known_response(instruction_response_now, instruction_read_phase),
            known_response(data_response_now, data_read_phase), fence_rdy_now}),
        .q({instruction_response, data_response, fence_rdy})
    );

    gate_level_memory memory (
        .clk(clk),
        .n_rst(n_rst),
        .instruction_read(instruction_read),
        .instruction_address(instruction_address),
        .instruction_wait(instruction_wait_q),
        .instruction_error(instruction_error_q),
        .instruction_data(instruction_data_q),
        .data_read(data_read),
        .data_write(data_write),
        .data_address(data_address),
        .data_write_data(data_write_data),
        .data_mask(data_mask),
        .data_wait(data_wait_q),
        .data_error(data_error_q),
        .data_read_data(data_read_data_q)
    );

    gate_level_delay #(.WIDTH(132)) responses (
        .delay_ns(input_delay_ns),
        .d({instruction_wait_q, instruction_error_q, instruction_data_q,
            data_wait_q, data_error_q, data_read_data_q}),
        .q({instruction_wait, instruction_error, instruction_data,
            data_wait, data_error, data_read_data})
    );

    gate_level_harness #(.WIDTH(2 * REQUEST_W + 5)) harness (
        .clk(clk),
        .peripheral_clk(peripheral_clk),
        .n_rst(n_rst),
        .input_delay_ns(input_delay_ns),
        .response_delay_ns(response_delay_ns),
        // Qualify the native AHB phases before tracing; status stays visible.
        .observed({trace_request(instruction_request, instruction_write_phase),
                   trace_request(data_request, data_write_phase), fault, halted, flushed, fence_i_vld, fence_d_vld}),
        // Halt with flushed state and idle memory ports ends a +RUN_TO_HALT window.
        .halted(halted && flushed && cache_flushed && !instruction_read && !data_read && !data_write),
        .load_done(1'b1),
        .load_ready(),
        .window_done(window_done)
    );

    // The memory image at the end of the window goes to +DUMP.
    always @(posedge window_done) begin
        if ($value$plusargs("DUMP=%s", dump_path)) begin
            memory.dump(dump_path);
        end
        $finish;
    end
endmodule
