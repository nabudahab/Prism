`timescale 1ns/1ps
`include "amo_alu.sv"

// Standalone combinational amo_alu without clock, reset, forced signals or
// models. Every operation is checked against an independent reference over
// every pairing of the corner words and a fixed-seed random sweep, including
// signed/unsigned ordering across bit 31 and equal operands. AMO_SWAP, which
// the datapath sends around this unit, must return zero.
// Run: make sim configs/base.toml BENCH=amo_alu_tb.sv
module amo_alu_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    localparam int RANDOM_PAIRS = 20000;
    localparam int CORNER_COUNT = 8;
    localparam word_t CORNERS [CORNER_COUNT] = '{
        32'h00000000,
        32'h00000001,
        32'hffffffff,
        32'h80000000,
        32'h7fffffff,
        32'h80000001,
        32'h0000ffff,
        32'hfffffffe
    };
    localparam int OPERATION_COUNT = 9;
    localparam amo_op_t OPERATIONS [OPERATION_COUNT] = '{
        AMO_SWAP, AMO_ADD, AMO_XOR, AMO_AND, AMO_OR, AMO_MIN, AMO_MAX, AMO_MINU, AMO_MAXU
    };

    amo_op_t op;
    word_t loaded;
    word_t operand;
    word_t result;
    amo_alu DUT(.op(op), .loaded(loaded), .operand(operand), .result(result));

    int unsigned checked = 0;
    // Explicit xorshift32 state makes the stimulus identical across simulators.
    word_t random_state = 32'h616d6f31;

    function automatic word_t next_random();
        random_state ^= random_state << 13;
        random_state ^= random_state >> 17;
        random_state ^= random_state << 5;
        return random_state;
    endfunction

    function automatic word_t reference(input amo_op_t operation, input word_t old_word, input word_t rs2);
        case (operation)
            AMO_ADD: begin
                return old_word + rs2;
            end

            AMO_XOR: begin
                return old_word ^ rs2;
            end

            AMO_AND: begin
                return old_word & rs2;
            end

            AMO_OR: begin
                return old_word | rs2;
            end

            AMO_MIN: begin
                return $signed(old_word) <= $signed(rs2) ? old_word : rs2;
            end

            AMO_MAX: begin
                return $signed(old_word) >= $signed(rs2) ? old_word : rs2;
            end

            AMO_MINU: begin
                return old_word <= rs2 ? old_word : rs2;
            end

            AMO_MAXU: begin
                return old_word >= rs2 ? old_word : rs2;
            end

            default: begin
                return '0;
            end
        endcase
    endfunction

    task automatic check(input word_t old_word, input word_t rs2);
        for (int index = 0; index < OPERATION_COUNT; index++) begin
            op = OPERATIONS[index];
            loaded = old_word;
            operand = rs2;
            #1;
            assert (result === reference(op, old_word, rs2))
            else begin
                $fatal(1, "amo_alu.sv %s: loaded=%h operand=%h result=%h, expected %h",
                    op.name(), old_word, rs2, result, reference(op, old_word, rs2));
            end
            checked++;
        end
    endtask

    initial begin
        for (int first = 0; first < CORNER_COUNT; first++) begin
            for (int second = 0; second < CORNER_COUNT; second++) begin
                check(CORNERS[first], CORNERS[second]);
            end
        end

        for (int pair = 0; pair < RANDOM_PAIRS; pair++) begin
            word_t old_word;
            old_word = next_random();
            check(old_word, next_random());
        end
        $display("PASS amo_alu_tb: %0d checks", checked);
        $finish;
    end
endmodule
