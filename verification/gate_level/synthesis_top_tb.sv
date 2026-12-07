`timescale 1ns/1ps

`include "memory_map_pkg.vh"          // RAM_BASE, the reset entry of RAM-linked programs
`include "soc_config_pkg.vh"          // Installed RAM size

// SoC program fixture for synthesis_top RTL and netlists. It writes +IMAGE
// through the RAM debug port in reset, then runs from RAM_BASE with peripheral
// inputs and interrupts idle. It traces halted, the RAM debug-port scan word
// and every peripheral output declared by the SoC manifest, and reads +DUMP
// through the same port.
// Run: make gls configs/base.toml BOUNDARY=soc NETLIST=routed PLATFORM=nexys_video
module synthesis_top_tb;
`include "soc_gls_observation.vh"
    localparam int WORDS = soc_config_pkg::RAM_BYTES / 4;
    localparam int ADDR_W = soc_config_pkg::RAM_DEBUG_ADDR_W;
    localparam int OBSERVED_W = 1 + 32 + GLS_PERIPHERAL_TRACE_BITS;

    logic clk;
    logic peripheral_clk;
    logic n_rst;
    real input_delay_ns;
    logic window_done;
    logic load_ready;
    bit load_done;
    string image_path;
    string dump_path;

    logic [ADDR_W-1:0] dbg_scan = '0;
    logic [ADDR_W-1:0] dbg_addr;
    logic [31:0] load_word = '0;
    logic [31:0] dbg_data_in;
    logic load_write = 1'b0;
    logic dbg_write;
    logic [31:0] dbg_data_out;
    logic halted;
`ifdef PRISM_GLS_HAS_PERIPHERAL_OUTPUTS
    wire [GLS_PERIPHERAL_OUTPUT_BITS-1:0] peripheral_output_wires;
    logic [GLS_PERIPHERAL_TRACE_BITS-1:0] peripheral_outputs = '0;
`endif
    logic [OBSERVED_W-1:0] observed;
    logic [31:0] image [0:WORDS-1];

`ifdef PRISM_GATE_LEVEL_RTL
    synthesis_top #(
        .RESET_PC(memory_map_pkg::RAM_BASE)
    ) dut (
`else
    synthesis_top dut (
`endif
        .clk(clk),
        .n_rst(n_rst),
        .peripheral_clk(peripheral_clk),
        .peripheral_n_rst(n_rst), // the peripheral domain resets with the CPU
        .dbg_addr(dbg_addr),
        .dbg_write(dbg_write),
        .dbg_data_in(dbg_data_in),
        .dbg_data_out(dbg_data_out),
        .halted(halted),
`include "soc_gls_connections.vh"
        .soft_irq(1'b0),
        .timer_irq(1'b0),
        .external_irq(1'b0)
    );

    gate_level_delay #(.WIDTH(ADDR_W + 1 + 32)) debug_input (
        .delay_ns(input_delay_ns),
        .d({dbg_scan, load_write, load_word}),
        .q({dbg_addr, dbg_write, dbg_data_in})
    );

`ifdef PRISM_GLS_HAS_PERIPHERAL_OUTPUTS
    assign observed = {halted, dbg_data_out, peripheral_outputs};

    // Peripheral outputs belong to the peripheral clock domain; capture them on
    // its rising edge before they enter the trace.
    always @(posedge peripheral_clk) begin
        peripheral_outputs <= GLS_PERIPHERAL_TRACE_BITS'(peripheral_output_wires);
    end
`else
    assign observed = {halted, dbg_data_out};
`endif

    gate_level_harness #(.WIDTH(OBSERVED_W), .LOAD_IMAGE(1)) harness (
        .clk(clk),
        .peripheral_clk(peripheral_clk),
        .n_rst(n_rst),
        .input_delay_ns(input_delay_ns),
        .observed(observed),
        .halted(halted),
        .load_done(load_done),
        .load_ready(load_ready),
        .window_done(window_done)
    );

    initial begin
        if (!$value$plusargs("IMAGE=%s", image_path)) begin
            $fatal(1, "Supply +IMAGE");
        end
        $readmemh(image_path, image);
        wait (load_ready);
        // Drive each word after a rising edge and hold it through the next.
        for (int i = 0; i < WORDS; i++) begin
            @(posedge clk);
            dbg_scan <= ADDR_W'(i);
            load_word <= image[i];
            load_write <= 1'b1;
        end
        @(posedge clk);
        load_write <= 1'b0;
        dbg_scan <= '0;
        load_done = 1'b1;
    end

    // Walk dbg_addr through every RAM word, one per cycle, so the trace
    // records RAM contents alongside halted and any peripheral outputs.
    always @(posedge clk) begin
        if (n_rst && !window_done) begin
            dbg_scan <= (dbg_scan == ADDR_W'(WORDS - 1)) ? '0 : dbg_scan + 1'b1;
        end
    end

    // After the window, read every RAM word through the debug port into +DUMP
    // while the program waits in WFI. A read returns on the second rising
    // edge after its address changes.
    always @(posedge window_done) begin
        repeat (4) begin
            @(posedge clk);
        end
        for (int i = 0; i < WORDS + 2; i++) begin
            @(posedge clk);
            if (i >= 2) begin
                image[i - 2] = dbg_data_out;
            end
            if (i < WORDS) begin
                dbg_scan <= ADDR_W'(i);
            end
        end
        if ($value$plusargs("DUMP=%s", dump_path)) begin
            $writememh(dump_path, image);
        end
        $finish;
    end
`ifdef PRISM_GLS_HAS_PERIPHERAL_OUTPUTS
`undef PRISM_GLS_HAS_PERIPHERAL_OUTPUTS
`endif
endmodule
