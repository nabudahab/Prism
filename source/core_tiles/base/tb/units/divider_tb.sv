`timescale 1ns/1ps
`include "divider_if.vh"
`include "divider.sv"

// Standalone divider with a 10 ns clock and asynchronous active-low reset.
// A RISC-V arithmetic model checks corner pairs and seeded random/small
// operands for all four operations, exact latency, delayed consume, consecutive
// operations, reuse chains and abandonment during iteration or after completion.
// Transfer outputs are checked before consume edges, with sign applied here.
// Inputs are driven between sampling edges.
// DIV_BITS selects quotient bits per iteration; each trial checks its latency.
// Run: make sim configs/base.toml BENCH=source/core_tiles/base/tb/units/divider_tb.sv
module divider_tb #(
    parameter int DIV_BITS = core_uarch_pkg::DIV_BITS
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    localparam int STEPS = (32 + DIV_BITS - 1) / DIV_BITS;
    localparam int CORNER_COUNT = 14;
    localparam word_t CORNERS[CORNER_COUNT] = '{
        32'h0, 32'h1, 32'hffffffff, 32'h2, 32'h7, 32'hfffffff9,
        32'h80000000, 32'h7fffffff, 32'h80000001, 32'h0000ffff,
        32'h00010000, 32'hffff0001, 32'hdeadbeef, 32'h55555555
    };
    logic clk = 1'b0;
    logic n_rst = 1'b0;
    divider_if divif();
    divider #(.DIV_BITS(DIV_BITS)) DUT(.clk(clk), .n_rst(n_rst), .divif(divif));
    word_t random_state = 32'h64697631; // reproducible xorshift seed
    int checked = 0;
    int abandoned = 0;
    int delayed = 0;
    always #5 clk = !clk;

    function automatic word_t next_random();
        // Xorshift32 uses the (13, 17, 5) shift triple.
        random_state = random_state ^ (random_state << 13);
        random_state = random_state ^ (random_state >> 17);
        random_state = random_state ^ (random_state << 5);
        return random_state;
    endfunction

    function automatic word_t reference_divide(input word_t a, input word_t b, input divop_t op);
        if (b == '0) begin
            return op[1] ? a : 32'hffffffff;
        end
        if (!op[0] && a == 32'h80000000 && b == 32'hffffffff) begin
            return op[1] ? 32'h0 : 32'h80000000;
        end
        case (op)
            DIV_SIGNED: begin
                return $signed(a) / $signed(b);
            end

            DIV_UNSIGNED: begin
                return a / b;
            end

            REM_SIGNED: begin
                return $signed(a) % $signed(b);
            end

            REM_UNSIGNED: begin
                return a % b;
            end
        endcase
        return 'x;
    endfunction

    task automatic check_result(input word_t expected);
        word_t result;
        result = divif.transfer_negate ? -divif.transfer_magnitude : divif.transfer_magnitude;
        assert (divif.request && !divif.hold && !$isunknown(result) && result === expected)
        else begin
            $fatal(1, "DIV_BITS=%0d got=%h expected=%h", DIV_BITS, result, expected);
        end
    endtask

    function automatic int expected_edges(input word_t a, input word_t b, input divop_t op);
        word_t length_bound;
        int length;
        // The negative-dividend bound counts groups in parallel with negation.
        length_bound = (!op[0] && a[31]) ? {~a[30:0], 1'b1} : a;
        length = 0;
        for (int bit_index = 0; bit_index < 32; bit_index++) begin
            if (length_bound[bit_index]) begin
                length = bit_index + 1;
            end
        end
        if (b == '0 || length == 0) begin
            return 1;
        end
        return (length + DIV_BITS - 1) / DIV_BITS;
    endfunction

    task automatic operation(
        input word_t a,
        input word_t b,
        input divop_t op,
        input int wait_cycles,
        input bit reuse_result = 1'b0
    );
        word_t expected;
        int edges;
        expected = reference_divide(a, b, op);
        @(negedge clk);
        divif.request = 1'b1;
        divif.consume = 1'b0;
        divif.reuse = reuse_result;
        divif.operand_a = a;
        divif.operand_b = b;
        divif.op = op;
        edges = reuse_result ? 0 : expected_edges(a, b, op);
        // Reuse permits consume at capture.
        if (edges == 0) begin
            divif.consume = wait_cycles == 0;
        end
        #1;
        assert (divif.hold == (edges != 0))
        else begin
            $fatal(1, "Capture-cycle hold %b for edges %0d", divif.hold, edges);
        end
        // These edges precede transfer: capture, then all but the final
        // iteration. A zero divisor or dividend releases hold immediately
        // after capture.
        for (int edge_index = 0; edge_index < edges; edge_index++) begin
            @(posedge clk);
            #1;
            assert (divif.hold == (edge_index != edges - 1))
            else begin
                $fatal(1, "Incorrect hold latency at edge %0d width %0d", edge_index, DIV_BITS);
            end
        end
        if (edges != 0) begin
            @(negedge clk);
            divif.consume = wait_cycles == 0;
        end
        @(posedge clk);
        check_result(expected);
        #1;
        // Withheld consume enters DONE; operands may change after capture.
        for (int cycle = 0; cycle < wait_cycles; cycle++) begin
            @(negedge clk);
            divif.reuse = 1'b0;
            divif.operand_a = next_random();
            divif.operand_b = next_random();
            divif.op = divop_t'(2'(cycle));
            divif.consume = cycle == wait_cycles - 1;
            #1;
            assert (!divif.hold)
            else begin
                $fatal(1, "DONE asserted hold");
            end
            @(posedge clk);
            check_result(expected);
            #1;
            delayed++;
        end
        // The next call can capture at the next rising edge, with no idle edge.
        divif.request = 1'b0;
        divif.consume = 1'b0;
        checked++;
    endtask

    task automatic abandon(input int iterations);
        @(negedge clk);
        divif.request = 1'b1;
        divif.consume = 1'b0;
        divif.reuse = 1'b0;
        divif.operand_a = next_random();
        divif.operand_b = next_random();
        divif.op = divop_t'(2'(iterations));
        repeat (iterations + 1) begin
            @(posedge clk);
            #1;
        end
        @(negedge clk);
        divif.request = 1'b0;
        @(posedge clk);
        #1;
        abandoned++;
    endtask

    initial begin
        word_t a;
        word_t b;
        divif.request = 1'b0;
        divif.consume = 1'b0;
        divif.reuse = 1'b0;
        divif.operand_a = '0;
        divif.operand_b = '0;
        divif.op = DIV_SIGNED;
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1'b1;
        for (int ai = 0; ai < CORNER_COUNT; ai++) begin
            for (int bi = 0; bi < CORNER_COUNT; bi++) begin
                for (int op = 0; op < 4; op++) begin
                    // Trial 1: fresh capture, consume delayed by op cycles.
                    // Trial 2: reuse selecting the other result, consumed at capture.
                    // Trial 3: reuse selecting op's result, consume delayed three cycles.
                    // Trial 4: reuse abandoned while DONE holds its result.
                    operation(CORNERS[ai], CORNERS[bi], divop_t'(2'(op)), op);
                    operation(CORNERS[ai], CORNERS[bi], divop_t'(2'(op ^ 2)), 0, 1'b1);
                    operation(CORNERS[ai], CORNERS[bi], divop_t'(2'(op)), 3, 1'b1);
                    @(negedge clk);
                    divif.request = 1'b1;
                    divif.reuse = 1'b1;
                    divif.operand_a = CORNERS[ai];
                    divif.operand_b = CORNERS[bi];
                    divif.op = divop_t'(2'(op ^ 2));
                    #1;
                    assert (!divif.hold)
                    else begin
                        $fatal(1, "Abandoned reuse asserted hold at capture");
                    end
                    @(posedge clk);
                    #1;
                    // DONE holds the reselected result until abandonment.
                    check_result(reference_divide(CORNERS[ai], CORNERS[bi], divop_t'(2'(op ^ 2))));
                    @(negedge clk);
                    divif.request = 1'b0;
                    @(posedge clk);
                    #1;
                    abandoned++;
                end
            end
        end
        // 18,000 trials mix full-width data with an 8-bit divisor every third
        // trial and a 16-bit dividend every fifth. Every 29th delays consume
        // by three cycles; every 17th abandons at a varying iteration.
        for (int index = 0; index < 18000; index++) begin
            a = next_random();
            b = next_random();
            if (index % 3 == 0) begin
                b = b & 32'hff;
            end
            if (index % 5 == 0) begin
                a = a & 32'hffff;
            end
            operation(a, b, divop_t'(2'(index)), index % 29 == 0 ? 3 : 0);
            if (index % 17 == 0) begin
                abandon(index % (STEPS + 2));
            end
        end
        // Reset abandons captured work before the following checked operation.
        @(negedge clk);
        divif.request = 1'b1;
        @(posedge clk);
        #1;
        n_rst = 1'b0;
        divif.request = 1'b0;
        @(negedge clk);
        n_rst = 1'b1;
        operation(32'h80000000, 32'hffffffff, DIV_SIGNED, 4);
        $display("PASS: divider bits=%0d checked=%0d abandoned=%0d delayed=%0d seed=64697631",
            DIV_BITS, checked, abandoned, delayed);
        $finish;
    end
endmodule
