`timescale 1ns/1ps

// One soc_reset_controller per trial, with a hand-stepped peripheral clock and
// bench-driven witnesses that stand in for soc_reset_leaf instances. Fast
// witnesses rise before the first sequencer edge after reset_active, as from a
// leaf clock much faster than the sequencer's; late and stopped witnesses hold
// one block or one tile leaf back. With CPU_BLOCKS > 1 the last tile leaf
// stands for a tile on its own clock, which the bench can stop.
// Checks the documented sequence: a request snapshots EXEMPT and asserts
// reset_active and cpu_hold; acknowledge waits for every assertion witness and
// at least four sequencer edges with reset_active high; reset_active holds
// until the request drops; cpu_hold releases only after every block's release
// witness; a stopped local clock never acknowledges; a second request follows
// a completed sequence, and one that arrives while a stopped tile clock
// withholds one tile leaf's release witness, the others released, waits for
// that witness; a board reset during a sequence acknowledges the pending
// request, which starts no further sequence.
// Trial key: BLOCKS=1/CPU_BLOCKS=1/EXEMPT_WORDS=1 is the smallest instance;
// BLOCKS=4/CPU_BLOCKS=1/EXEMPT_WORDS=2 delays a middle block's witnesses
// independently; BLOCKS=2/CPU_BLOCKS=3 adds two tile clock domains.
// Run: make sim source/soc/component.toml BENCH=soc_reset_controller_tb
module soc_reset_controller_trial #(
    parameter int BLOCKS = 1,
    parameter int CPU_BLOCKS = 1,
    parameter int EXEMPT_WORDS = 1
) (
    output bit done
);
    // The documented minimum count of sequencer edges with reset_active high,
    // up to and including the edge that raises acknowledge.
    localparam int MINIMUM_HOLD_EDGES = 4;

    logic clk = 0;
    logic board_n_rst = 0;
    logic request = 0;
    logic [EXEMPT_WORDS-1:0][31:0] exempt = '0;
    logic [BLOCKS-1:0] observed = '0;
    logic [BLOCKS-1:0] released = '0;
    logic [CPU_BLOCKS-1:0] cpu_observed = '0;
    logic [CPU_BLOCKS-1:0] cpu_released = '0;
    // The tile leaf whose clock the bench stops.
    localparam logic [CPU_BLOCKS-1:0] STOPPED_LEAF = CPU_BLOCKS'(1) << (CPU_BLOCKS - 1);
    logic [EXEMPT_WORDS-1:0][31:0] exempt_snapshot;
    logic reset_active;
    logic cpu_hold;
    logic acknowledge;

    soc_reset_controller #(.BLOCKS(BLOCKS), .CPU_BLOCKS(CPU_BLOCKS), .EXEMPT_WORDS(EXEMPT_WORDS)) dut (
        .clk(clk), .board_n_rst(board_n_rst), .request(request), .exempt(exempt),
        .observed(observed), .released(released), .cpu_observed(cpu_observed),
        .cpu_released(cpu_released), .exempt_snapshot(exempt_snapshot),
        .reset_active(reset_active), .cpu_hold(cpu_hold), .acknowledge(acknowledge)
    );

    task automatic check(input bit condition, input string message);
        if (!condition) begin
            $fatal(1, "soc_reset_controller_tb BLOCKS=%0d CPU_BLOCKS=%0d: %s (reset_active=%0b cpu_hold=%0b acknowledge=%0b)",
                   BLOCKS, CPU_BLOCKS, message, reset_active, cpu_hold, acknowledge);
        end
    endtask

    // One sequencer rising edge, then settle before the caller samples.
    task automatic cycle;
        #5;
        clk = 1;
        #1;
        #4;
        clk = 0;
    endtask

    function automatic logic [EXEMPT_WORDS-1:0][31:0] pattern(input logic [31:0] seed);
        logic [EXEMPT_WORDS-1:0][31:0] value;
        for (int word = 0; word < EXEMPT_WORDS; word++) begin
            value[word] = seed ^ (32'h01010101 * 32'(word + 1));
        end
        return value;
    endfunction

    // Release every block and the CPU, as leaves report after reset_active
    // and cpu_hold fall, and wait for the sequencer to return to IDLE.
    // With early_request, the stopped leaf's clock stops after cpu_hold falls:
    // that leaf keeps the stale assertion witness and reports no release while
    // the other tile leaves release and the request for the sequence seeded by
    // next_seed arrives. The sequencer holds that request until the stopped
    // leaf's release witness returns.
    task automatic finish_release(input string label, input bit early_request = 0,
        input logic [31:0] next_seed = '0);
        int edges;
        released = '1;
        edges = 0;
        while (cpu_hold) begin
            cycle();
            edges++;
            check(edges <= 8, $sformatf("%s: cpu_hold stays set after every block released", label));
        end
        if (early_request) begin
            cpu_observed = STOPPED_LEAF;
            cpu_released = ~STOPPED_LEAF;
            exempt = pattern(next_seed);
            request = 1;
            repeat (12) begin
                cycle();
                check(!reset_active && !acknowledge && !cpu_hold,
                      $sformatf("%s: request accepted before every tile release witness", label));
            end
            cpu_observed = '0;
        end
        cpu_released = '1;
        repeat (4) begin
            cycle();
        end
    endtask

    // A complete sequence. The blocks in late_mask, and the stopped tile leaf
    // with late_cpu, report assertion late_edges sequencer edges after
    // reset_active rises; the others report before the first edge.
    task automatic sequence_reset(input string label, input logic [31:0] seed,
        input logic [BLOCKS-1:0] late_mask, input bit late_cpu, input int late_edges,
        input bit early_next = 0, input logic [31:0] next_seed = '0);
        logic [EXEMPT_WORDS-1:0][31:0] requested;
        int held_edges;
        int edges;
        requested = pattern(seed);
        exempt = requested;
        request = 1;
        edges = 0;
        while (!reset_active) begin
            cycle();
            edges++;
            check(edges <= 3, $sformatf("%s: request does not assert reset_active", label));
            check(!acknowledge, $sformatf("%s: acknowledge before reset_active", label));
        end
        check(cpu_hold, $sformatf("%s: cpu_hold clear while reset_active is set", label));
        check(exempt_snapshot == requested, $sformatf("%s: EXEMPT snapshot differs from the request value", label));
        exempt = ~requested;
        released = '0;
        cpu_released = '0;
        #1;
        observed = ~late_mask;
        cpu_observed = late_cpu ? ~STOPPED_LEAF : '1;

        // Count sequencer edges with reset_active high, including the edge
        // that raises acknowledge.
        held_edges = 0;
        while (!acknowledge) begin
            cycle();
            held_edges++;
            check(reset_active, $sformatf("%s: reset_active fell before acknowledge", label));
            check(held_edges <= late_edges + 12, $sformatf("%s: no acknowledge after every witness", label));
            if (acknowledge) begin
                check(&observed && &cpu_observed,
                      $sformatf("%s: acknowledge before every block reported assertion", label));
                check(held_edges >= MINIMUM_HOLD_EDGES,
                      $sformatf("%s: acknowledge after %0d held edges, before the minimum hold of %0d",
                                label, held_edges, MINIMUM_HOLD_EDGES));
            end
            if (held_edges == late_edges) begin
                observed = '1;
                cpu_observed = '1;
            end
        end
        check(exempt_snapshot == requested, $sformatf("%s: EXEMPT snapshot follows EXEMPT during reset", label));

        // The requester holds the request until acknowledge and then drops it.
        repeat (3) begin
            cycle();
            check(reset_active && acknowledge && cpu_hold,
                  $sformatf("%s: sequence advanced while the request was held", label));
        end
        request = 0;
        edges = 0;
        while (reset_active) begin
            cycle();
            edges++;
            check(edges <= 2, $sformatf("%s: reset_active stays set after the request dropped", label));
        end
        check(!acknowledge, $sformatf("%s: acknowledge outlives reset_active", label));
        #1;
        observed = '0;
        cpu_observed = '0;

        // Blocks release in turn; the CPU stays held until the last reports.
        for (int block = 0; block < BLOCKS; block++) begin
            repeat (4) begin
                cycle();
                check(cpu_hold, $sformatf("%s: cpu_hold cleared before block %0d released", label, block));
            end
            released[block] = 1;
        end
        finish_release(label, early_next, next_seed);
        if (!early_next) begin
            check(!reset_active && !acknowledge && !cpu_hold, $sformatf("%s: final state", label));
        end
    endtask

    // Board reset arrives held_edges sequencer edges after reset_active rises.
    // The requester drops its request on the first edge that samples acknowledge.
    task automatic interrupted_sequence(input string label, input int held_edges);
        request = 1;
        while (!reset_active) begin
            cycle();
        end
        released = '0;
        cpu_released = '0;
        repeat (held_edges) begin
            cycle();
        end
        board_n_rst = 0;
        #1;
        check(acknowledge && !reset_active && cpu_hold,
              $sformatf("%s: board reset leaves the request unacknowledged", label));
        cycle();
        request = 0;
        board_n_rst = 1;
        repeat (6) begin
            cycle();
            check(!reset_active && cpu_hold, $sformatf("%s: state after board release", label));
        end
        finish_release(label);
        repeat (8) begin
            cycle();
            check(!reset_active && !cpu_hold && !acknowledge, $sformatf("%s: second sequence", label));
        end
    endtask

    initial begin
        repeat (3) begin
            cycle();
        end
        check(!reset_active && cpu_hold && acknowledge, "board reset values");

        // Board release waits for the blocks' release witnesses before the CPU.
        board_n_rst = 1;
        repeat (6) begin
            cycle();
            check(cpu_hold && !reset_active, "cpu_hold cleared before blocks released after board reset");
        end
        finish_release("board release");
        check(!reset_active && !cpu_hold, "idle after board release");

        sequence_reset("fast witnesses", 32'h1234abcd, '0, 0, 0);
        sequence_reset("repeat fast witnesses", 32'h0f0f5a5a, '0, 0, 0);
        sequence_reset("late block", 32'h80000001, BLOCKS'(1) << (BLOCKS / 2), 0, 9);
        sequence_reset("stopped tile clock", 32'hfedcba98, '0, 1, 40);
        sequence_reset("request before CPU release", 32'h3c3c9696, '0, 0, 0, 1, 32'h5aa5c33c);
        sequence_reset("early request sequence", 32'h5aa5c33c, '0, 0, 0);
        interrupted_sequence("board reset during assertion", 1);
        sequence_reset("after interrupted sequence", 32'h69966996, '0, 0, 0);
        $display("PASS soc_reset_controller_tb BLOCKS=%0d CPU_BLOCKS=%0d EXEMPT_WORDS=%0d", BLOCKS, CPU_BLOCKS,
            EXEMPT_WORDS);
        done = 1;
    end
endmodule

module soc_reset_controller_tb;
    bit narrow_done;
    bit wide_done;
    bit tiles_done;

    soc_reset_controller_trial #(.BLOCKS(1), .CPU_BLOCKS(1), .EXEMPT_WORDS(1)) narrow (.done(narrow_done));
    soc_reset_controller_trial #(.BLOCKS(4), .CPU_BLOCKS(1), .EXEMPT_WORDS(2)) wide (.done(wide_done));
    soc_reset_controller_trial #(.BLOCKS(2), .CPU_BLOCKS(3), .EXEMPT_WORDS(1)) tiles (.done(tiles_done));

    initial begin
        wait (narrow_done && wide_done && tiles_done);
        $display("PASS soc_reset_controller_tb: minimum hold, witnesses, EXEMPT snapshot, ordered release");
        $finish;
    end

    initial begin
        #200000;
        $fatal(1, "soc_reset_controller_tb timeout");
    end
endmodule
