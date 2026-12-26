`timescale 1ns/1ps

// Clock, reset and output trace shared by the gate-level benches. Each bench
// runs once against RTL and once against the netlist; scripts/gate_level.py
// (make gls) compares the two traces written here.
// Plusargs: +CLOCK_PERIOD_PS (required), +PERIPHERAL_PERIOD_PS (default 10000),
// +TRACE (required), +CYCLES or +RUN_TO_HALT, +MAX_CYCLES (default 1000000).
// RESET_SETTLE_NS budgets routed asynchronous-reset propagation with both
// clocks stopped; every register receives reset release before execution starts.
// Set it above the longest reset path delay plus register recovery time.
// RETIRED_W is the number of low observed bits that carry retirement records
// (datapath_report_pkg.vh). GATE_LEVEL_RETIRED is printed when the window sees
// one of them set, so the report can say whether records were compared.
// With LOAD_IMAGE, load_ready permits the bench to drive its loader after
// global reset. The harness keeps both clocks running in reset until load_done.
module gate_level_harness #(
    parameter int WIDTH = 1,
    parameter int RETIRED_W = 0,
    parameter int RESET_CYCLES = 16,
    parameter real RESET_SETTLE_NS = 200.0,
    parameter bit LOAD_IMAGE = 0
) (
    output logic clk,
    output logic peripheral_clk,
    output logic n_rst,
    output real input_delay_ns,
    output real response_delay_ns,
    input logic [WIDTH-1:0] observed,
    input logic halted,
    input logic load_done,
    output logic load_ready,
    output logic window_done
);
    localparam logic [WIDTH-1:0] RETIRED_BITS = ~({WIDTH{1'b1}} << RETIRED_W);

    int clock_period_ps;
    int peripheral_period_ps = 10000;
    int window_cycles = 0;
    int max_cycles = 1000000;
    bit run_to_halt;
    int cycle = 0;
    int trace;
    string trace_path;
    logic [WIDTH-1:0] previous;
    bit retired_seen;
    logic released = 1'b0;
    logic clocks_running = 1'b1;

    initial begin
        if (!$value$plusargs("CLOCK_PERIOD_PS=%d", clock_period_ps) || clock_period_ps < 2) begin
            $fatal(1, "Supply +CLOCK_PERIOD_PS");
        end
        if (!$value$plusargs("TRACE=%s", trace_path)) begin
            $fatal(1, "Supply +TRACE");
        end
        void'($value$plusargs("PERIPHERAL_PERIOD_PS=%d", peripheral_period_ps));
        void'($value$plusargs("CYCLES=%d", window_cycles));
        void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
        run_to_halt = $test$plusargs("RUN_TO_HALT");
        if (window_cycles <= 0 && !run_to_halt) begin
            $fatal(1, "Supply +CYCLES or +RUN_TO_HALT");
        end
        // The place/route boundary profiles in scripts/vivado/gate_level.tcl
        // assume these delays: registered responses a quarter period after
        // the edge, same-cycle responses an eighth of a period after they change.
        input_delay_ns = clock_period_ps / 4000.0;
        response_delay_ns = clock_period_ps / 8000.0;
        trace = $fopen(trace_path, "w");
        if (trace == 0) begin
            $fatal(1, "Cannot open %s", trace_path);
        end
    end

    initial begin
        clk = 1'b1;
        #1;
        forever begin
            #(clock_period_ps / 2000.0);
            if (clocks_running) begin
                clk = !clk;
            end
            else begin
                clk = 1'b0;
                wait (clocks_running);
                clk = 1'b1;
            end
        end
    end

    // peripheral_clk rises half its period after each clk rising edge when the
    // clk period is a multiple of the peripheral period, so signals crossing
    // between the domains are captured on the same edge in both runs.
    initial begin
        peripheral_clk = 1'b0;
        #1;
        forever begin
            #(peripheral_period_ps / 2000.0);
            if (clocks_running) begin
                peripheral_clk = !peripheral_clk;
            end
            else begin
                peripheral_clk = 1'b0;
                wait (clocks_running);
            end
        end
    end

    // Hold reset past glbl's 100-ns GSR pulse. Reset routing is false-pathed
    // and can exceed a clock period, so stop both clocks before releasing it.
    initial begin
        n_rst = 1'b0;
        window_done = 1'b0;
        load_ready = 1'b0;
        repeat (RESET_CYCLES) begin
            @(negedge clk);
        end
        while ($realtime < 200.0) begin
            @(negedge clk);
        end
        if (LOAD_IMAGE) begin
            load_ready = 1'b1;
            wait (load_done);
            @(negedge clk);
        end
        clocks_running = 1'b0;
        // One period of each clock lets both generators reach their low wait.
        #((clock_period_ps + peripheral_period_ps) / 1000.0);
        n_rst = 1'b1;
        #(RESET_SETTLE_NS);
        released = 1'b1;
        clocks_running = 1'b1;
    end

    // Cycle c is the c-th clk rising edge after reset release. Sampling here
    // reads `observed` before any flop updates it on this edge, so the value
    // is what the wrapper settled to during cycle c-1. Each trace line is
    // "c value" (hex, x/z kept), written for cycle 1 and on every change.
    always @(posedge clk) begin
        if (released && !window_done) begin
            cycle = cycle + 1;
            if (cycle == 1 || observed !== previous) begin
                $fdisplay(trace, "%0d %h", cycle, observed);
            end
            previous = observed;
            if ((|(observed & RETIRED_BITS)) === 1'b1) begin
                retired_seen = 1'b1;
            end

            // The window ends at the first sampled halt (+RUN_TO_HALT) or at
            // cycle +CYCLES; reaching +MAX_CYCLES first is fatal.
            if (run_to_halt && halted === 1'b1) begin
                $display("GATE_LEVEL_HALT cycle=%0d", cycle);
                window_done = 1'b1;
            end
            else if (window_cycles > 0 && cycle == window_cycles) begin
                window_done = 1'b1;
            end
            else if (cycle >= max_cycles) begin
                $fatal(1, "No halt or window end after %0d cycles", cycle);
            end
            if (window_done) begin
                $fclose(trace);
                $display("GATE_LEVEL_WINDOW cycles=%0d", cycle);
                if (retired_seen) begin
                    $display("GATE_LEVEL_RETIRED");
                end
            end
        end
    end
endmodule

// Applies bench-generated responses delay_ns after they change (transport:
// every change is kept). Benches pass the harness's input_delay_ns or
// response_delay_ns to match their boundary profile.
module gate_level_delay #(
    parameter int WIDTH = 1
) (
    input real delay_ns,
    input logic [WIDTH-1:0] d,
    output logic [WIDTH-1:0] q
);
    always @(d) begin
        q <= #(delay_ns) d;
    end
endmodule
