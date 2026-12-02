`timescale 1ns/1ps
`include "branch_control_if.vh"
`include "datapath_packets_pkg.vh"

// Combinational decoder and branch resolver with deterministic corner/random operands.
// Checks comparison polarity, jump actions and every prediction/target mismatch encoding.
// Run: make sim configs/base.toml BENCH=source/core_tiles/base/tb/units/branch_control_tb.sv
module branch_control_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    branch_control_if cif();
    control_if decoder();
    control decode(.cif(decoder));
    pcSRC_t prediction = CONTINUE;
    logic target_wrong = 0;
    assign cif.control = decoder.control.branch;
    assign cif.expected_result = prediction ^ decoder.control.branch.invert;
    assign cif.static_error = prediction[1] || (prediction && target_wrong);
    branch_control DUT(.cif(cif));
    word_t corners[8] = '{32'h0, 32'h1, 32'h7fffffff, 32'h80000000,
        32'hffffffff, 32'hfffffffe, 32'h40000000, 32'hc0000000};
    word_t random_state = 32'h76543210;
    int checks = 0;

    function automatic word_t next_random(input word_t value);
        value ^= value << 13;
        value ^= value >> 17;
        value ^= value << 5;
        return value;
    endfunction

    task automatic check_prediction(input logic taken);
        // Prediction encoding: 0=CONTINUE, 1=BRANCH; 2/3 force recovery.
        // Cross all four with correct/wrong targets.
        for (int pred = 0; pred < 4; pred++) begin
            for (int wrong = 0; wrong < 2; wrong++) begin
                prediction = pcSRC_t'(pred);
                target_wrong = 1'(wrong);
                #1;
                assert (cif.prediction_wrong === branch_prediction_wrong(taken, prediction, target_wrong))
                else begin
                    $fatal(1, "Predecoded mismatch: instruction=%h pred=%0d target=%0d", decoder.instruction.raw, pred, wrong);
                end

                checks++;
            end
        end
    endtask

    task automatic check_branch(input word_t a,
        b,
        input logic [2:0] condition);
        logic expected;
        decoder.instruction.raw = 32'h00000063; // beq x0,x0,+0
        decoder.instruction.b.funct3 = funct3_b_t'(condition);
        cif.rdat1 = a;
        cif.rdat2 = b;
        // funct3: 0 BEQ, 1 BNE, 4 BLT, 5 BGE, 6 BLTU, 7 BGEU.
        // Reserved 2/3 decode to zero controls and therefore do not take the branch.
        case (condition)
            3'd0: begin
                expected = a == b;
            end

            3'd1: begin
                expected = a != b;
            end

            3'd4: begin
                expected = $signed(a) < $signed(b);
            end

            3'd5: begin
                expected = $signed(a) >= $signed(b);
            end

            3'd6: begin
                expected = a < b;
            end

            3'd7: begin
                expected = a >= b;
            end

            default: begin
                expected = 0;
            end
        endcase
        #1;
        assert (cif.pcSRC === (expected ? BRANCH : CONTINUE) && cif.taken === expected)
        else begin
            $fatal(1, "Branch condition %0d, A=%x B=%x: got %b expected taken=%b", condition, a, b, cif.pcSRC, expected);
        end

        checks++;
        // Compare the complete predecoded path with the reference predicate for
        // every prediction/target combination, including reserved funct3.
        check_prediction(expected);
    endtask

    initial begin
        // Cross eight signed/unsigned boundary operands, then 4096 deterministic random
        // pairs. Every fourth random pair is equal to exercise EQ/NE alongside ordering.
        for (int a = 0; a < 8; a++) begin
            for (int b = 0; b < 8; b++) begin
                for (int condition = 0; condition < 8; condition++) begin
                    check_branch(corners[a], corners[b], 3'(condition));
                end
            end
        end

        for (int sample = 0; sample < 4096; sample++) begin
            word_t a,
            b;
            random_state = next_random(random_state);
            a = random_state;
            random_state = next_random(random_state);
            b = sample % 4 == 0 ? a : random_state;
            for (int condition = 0; condition < 8; condition++) begin
                check_branch(a, b, 3'(condition));
            end
        end
        decoder.instruction.raw = 32'h0000006f; // jal x0,+0
        #1;
        assert (cif.pcSRC === BRANCH && cif.taken === 1'b1)
        else begin
            $fatal(1, "JAL action");
        end
        checks++;
        check_prediction(1'b1);
        decoder.instruction.raw = 32'h00000067; // jalr x0,0(x0)
        #1;
        assert (cif.pcSRC === BRANCH && cif.taken === 1'b1)
        else begin
            $fatal(1, "JALR action");
        end
        checks++;
        check_prediction(1'b1);
        decoder.instruction.raw = 32'h00000013; // addi x0,x0,0
        #1;
        assert (cif.pcSRC === CONTINUE && cif.taken === 1'b0)
        else begin
            $fatal(1, "ALU action");
        end
        checks++;
        check_prediction(1'b0);
        // Compare the predicate with the resolved action for every prediction,
        // target mismatch and occupancy combination.
        for (int taken = 0; taken < 2; taken++) begin
            for (int prediction = 0; prediction < 4; prediction++) begin
                for (int target_wrong = 0; target_wrong < 2; target_wrong++) begin
                    for (int valid = 0; valid < 2; valid++) begin
                        pcSRC_t actual_action;
                        pcSRC_t predicted_action;
                        logic expected;
                        logic actual;
                        actual_action = taken ? BRANCH : CONTINUE;
                        predicted_action = pcSRC_t'(prediction);
                        expected = valid && ((actual_action != predicted_action) ||
                            (taken && target_wrong));
                        actual = valid && branch_prediction_wrong(1'(taken),
                            predicted_action, 1'(target_wrong));
                        assert (actual === expected)
                        else begin
                            $fatal(1, "Misprediction predicate mismatch");
                        end
                        checks++;
                    end
                end
            end
        end

        $display("PASS: %0d branch comparisons/actions/prediction checks", checks);
        $finish;
    end
endmodule
