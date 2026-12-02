`timescale 1ns/1ps
`include "multiplier_if.vh"
`include "multiplier.sv"

// Standalone multiplier and interface driven by a 10 ns clock, without reset,
// forced signals or external models. Full-width 64-bit arithmetic checks all
// four product halves over every directed corner pairing and a fixed-seed
// random sweep. Checks cover capture latency, consecutive captures, held
// results while inputs change, and X/Z exclusion after the first capture.
// Run: make sim configs/base.toml BENCH=multiplier_tb.sv
module multiplier_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    localparam int RANDOM_OPERATIONS = 100000;
    localparam int CORNER_COUNT = 11;
    localparam word_t CORNERS [CORNER_COUNT] = '{
        32'h00000000,
        32'h00000001,
        32'hffffffff,
        32'h80000000,
        32'h7fffffff,
        32'h0000ffff,
        32'h00010000,
        32'h00008000,
        32'hffff0000,
        32'hffff8000,
        32'h00007fff
    };

    logic clk = 1'b0;
    multiplier_if mulif();
    multiplier DUT(.clk(clk), .mulif(mulif));

    int unsigned checked_operations = 0;
    int unsigned hold_checks = 0;
    // Explicit xorshift32 state makes the stimulus identical across simulators.
    word_t random_state = 32'h6d756c31;
    word_t captured_a;
    word_t captured_b;
    mulop_t captured_op;
    word_t expected_result;

    always #5 clk = ~clk;

    function automatic word_t reference_product(
        input word_t operand_a,
        input word_t operand_b,
        input mulop_t op
    );
        logic [63:0] unsigned_a;
        logic [63:0] unsigned_b;
        logic signed [63:0] signed_a;
        logic signed [63:0] signed_b;
        logic [63:0] product;

        unsigned_a = {32'b0, operand_a};
        unsigned_b = {32'b0, operand_b};
        signed_a = {{32{operand_a[31]}}, operand_a};
        signed_b = {{32{operand_b[31]}}, operand_b};
        case (op)
            MUL_LOW: begin
                product = unsigned_a * unsigned_b;
                return product[31:0];
            end

            MUL_HIGH_SS: begin
                product = signed_a * signed_b;
                return product[63:32];
            end

            MUL_HIGH_SU: begin
                // Zero-extension keeps unsigned rs2 positive in signed 64-bit arithmetic.
                product = signed_a * $signed(unsigned_b);
                return product[63:32];
            end

            MUL_HIGH_UU: begin
                product = unsigned_a * unsigned_b;
                return product[63:32];
            end

            default: begin
                $fatal(1, "Invalid reference op=%b a=%08h b=%08h", op, operand_a, operand_b);
                return 'x;
            end
        endcase
    endfunction

    function automatic word_t next_random();
        random_state = random_state ^ (random_state << 13);
        random_state = random_state ^ (random_state >> 17);
        random_state = random_state ^ (random_state << 5);
        return random_state;
    endfunction

    task automatic check_result(input string phase);
        if ($isunknown(mulif.result) || mulif.result !== expected_result) begin
            $fatal(1, "%s op=%b a=%08h b=%08h expected=%08h actual=%08h", phase,
                captured_op, captured_a, captured_b, expected_result, mulif.result);
        end
    endtask

    task automatic capture_and_check(
        input word_t operand_a,
        input word_t operand_b,
        input mulop_t op
    );
        // Drive on the falling edge and sample after NBA/combinational settling.
        // Repeated calls capture on consecutive rising edges without an idle edge.
        @(negedge clk);
        mulif.operand_a = operand_a;
        mulif.operand_b = operand_b;
        mulif.op = op;
        mulif.load_enable = 1'b1;
        captured_a = operand_a;
        captured_b = operand_b;
        captured_op = op;
        expected_result = reference_product(operand_a, operand_b, op);
        @(posedge clk);
        #1;
        check_result("capture");
        checked_operations++;
    endtask

    task automatic hold_and_check(input int cycles);
        word_t held_result;

        held_result = mulif.result;
        for (int cycle = 0; cycle < cycles; cycle++) begin
            @(negedge clk);
            mulif.load_enable = 1'b0;
            mulif.operand_a = next_random();
            mulif.operand_b = next_random();
            mulif.op = mulop_t'(2'(int'(captured_op) + cycle + 1));
            #1;
            check_result("hold before edge");
            @(posedge clk);
            #1;
            check_result("hold after edge");
            if (mulif.result !== held_result) begin
                $fatal(1, "hold changed op=%b a=%08h b=%08h expected=%08h actual=%08h",
                    captured_op, captured_a, captured_b, held_result, mulif.result);
            end
            // A second input change in the captured-result cycle checks isolation
            // between edges as well as clock-enable behavior at the rising edge.
            mulif.operand_a = next_random();
            mulif.operand_b = next_random();
            mulif.op = mulop_t'(2'(int'(captured_op) + cycle + 2));
            #1;
            check_result("hold between edges");
            hold_checks++;
        end
    endtask

    initial begin
        word_t random_a;
        word_t random_b;

        mulif.operand_a = '0;
        mulif.operand_b = '0;
        mulif.op = MUL_LOW;
        mulif.load_enable = 1'b0;

        for (int a = 0; a < CORNER_COUNT; a++) begin
            for (int b = 0; b < CORNER_COUNT; b++) begin
                for (int op = 0; op < 4; op++) begin
                    capture_and_check(CORNERS[a], CORNERS[b], mulop_t'(2'(op)));
                end
            end
        end

        // Each signedness mode also owns a result across several withheld captures.
        for (int op = 0; op < 4; op++) begin
            capture_and_check(32'h80000001, 32'hffff8001, mulop_t'(2'(op)));
            hold_and_check(5);
        end

        for (int operation = 0; operation < RANDOM_OPERATIONS; operation++) begin
            random_a = next_random();
            random_b = next_random();
            // Cycling op guarantees 25000 random operands per product mode and
            // changes the operation on every adjacent capture in the sweep.
            capture_and_check(random_a, random_b, mulop_t'(2'(operation % 4)));
            if ((operation % 997) == 0) begin
                hold_and_check(3);
            end
        end
        hold_and_check(5);

        $display("PASS: multiplier checked %0d operations and %0d hold cycles (seed=6d756c31)",
            checked_operations, hold_checks);
        $finish;
    end
endmodule
