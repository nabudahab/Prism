`timescale 1ns/1ps

// One soc_reset_leaf with a hand-stepped local clock, so every check names the
// local rising edge it follows. Checks asynchronous assertion from source_n_rst
// and hold_reset without a clock, release on the third local rising edge after
// both allow it, restart of the count when reset reasserts mid-release, no
// release while the clock is stopped, and the board-domain witnesses: observed
// follows hold_reset one edge later, released follows n_rst one edge later, and
// board_n_rst clears both without disturbing n_rst.
// Run: make sim source/soc/component.toml BENCH=soc_reset_leaf_tb
module soc_reset_leaf_tb;
    logic clk = 0;
    logic source_n_rst = 0;
    logic board_n_rst = 0;
    logic hold_reset = 0;
    logic n_rst;
    logic observed;
    logic released;

    soc_reset_leaf dut (
        .clk(clk), .source_n_rst(source_n_rst), .board_n_rst(board_n_rst), .hold_reset(hold_reset),
        .n_rst(n_rst), .observed(observed), .released(released)
    );

    task automatic check(input bit condition, input string message);
        if (!condition) begin
            $fatal(1, "soc_reset_leaf_tb: %s (n_rst=%0b observed=%0b released=%0b)",
                   message, n_rst, observed, released);
        end
    endtask

    // One local rising edge, then settle before the caller samples.
    task automatic edge_clk;
        #5;
        clk = 1;
        #1;
    endtask

    task automatic low_clk;
        #4;
        clk = 0;
    endtask

    task automatic cycle;
        edge_clk();
        low_clk();
    endtask

    // Release from an asserted leaf: n_rst rises on exactly the third local
    // edge, and released follows on the next edge.
    task automatic expect_three_edge_release(input string label);
        for (int edges = 1; edges <= 3; edges++) begin
            edge_clk();
            check(n_rst == (edges == 3), $sformatf("%s: n_rst after local edge %0d", label, edges));
            check(!released, $sformatf("%s: released before n_rst was sampled high", label));
            low_clk();
        end
        edge_clk();
        check(n_rst && released, $sformatf("%s: released one edge after n_rst", label));
        low_clk();
    endtask

    initial begin
        repeat (3) begin
            cycle();
        end
        check(!n_rst && !observed && !released, "reset values");

        // Board reset released alone keeps the block in reset.
        board_n_rst = 1;
        repeat (4) begin
            cycle();
        end
        check(!n_rst && !released, "source_n_rst low holds the block");

        source_n_rst = 1;
        #1;
        check(!n_rst, "source release is synchronous");
        expect_three_edge_release("source release");

        // Assertion needs no clock edge.
        #2;
        source_n_rst = 0;
        #1;
        check(!n_rst, "source assertion is asynchronous");
        source_n_rst = 1;
        expect_three_edge_release("release after source pulse");

        // hold_reset asserts asynchronously and is witnessed on the next edge.
        #2;
        hold_reset = 1;
        #1;
        check(!n_rst && !observed, "hold assertion is asynchronous; observed waits for an edge");
        edge_clk();
        check(observed && !released, "observed and released after one held edge");
        low_clk();
        hold_reset = 0;
        edge_clk();
        check(!observed && !n_rst, "observed drops one edge after hold; n_rst still in release");
        low_clk();
        // The edge above was the first of the release count.
        edge_clk();
        check(!n_rst, "n_rst after second edge following hold release");
        low_clk();
        edge_clk();
        check(n_rst, "n_rst after third edge following hold release");
        low_clk();
        cycle();
        check(released, "released follows hold release");

        // Reassertion after two edges restarts the three-edge count.
        source_n_rst = 0;
        #1;
        source_n_rst = 1;
        cycle();
        cycle();
        check(!n_rst, "two edges do not release");
        source_n_rst = 0;
        #1;
        source_n_rst = 1;
        expect_three_edge_release("release after interrupted release");

        // A stopped clock never releases the block.
        source_n_rst = 0;
        #1;
        source_n_rst = 1;
        #1000;
        check(!n_rst, "release without local edges");
        expect_three_edge_release("release after stopped clock");

        // Board reset clears the witnesses only.
        #2;
        board_n_rst = 0;
        #1;
        check(n_rst && !observed && !released, "board reset clears witnesses without resetting the block");
        cycle();
        check(n_rst && !released, "witnesses held by board reset");
        board_n_rst = 1;
        cycle();
        check(released, "released witness resumes after board release");

        $display("PASS soc_reset_leaf_tb: asynchronous assertion, third-edge release, witnesses");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "soc_reset_leaf_tb timeout");
    end
endmodule
