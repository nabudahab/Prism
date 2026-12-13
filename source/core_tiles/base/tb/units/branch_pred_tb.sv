`timescale 1ns/1ps
`include "branch_pred_if.vh"

// Direct fetch words and rising-edge EX feedback exercise the selected
// direction policy, target aliasing, index widths and counter endpoints.
// The default configuration also runs the full burst and parcel sweep.
// Checks static B/J targets, with C also those of c.j, c.jal, c.beqz and
// c.bnez, and without C that those bit patterns predict CONTINUE at untrained
// and trained indices; the one-edge delay from feedback capture to
// training, first-training weak states, counter saturation, disabled/nonbranch
// feedback, reset and shared-index direction/target aliasing. Feedback
// enabled on consecutive edges trains every record, including two at one
// index. With C, feedback at each upper-parcel PC trains the entry that a
// lookup at that PC reads, and trained c.j/c.beqz targets keep bit 1.
// Run: make sim source/core_tiles/base/core.toml BENCH=branch_pred_tb.sv
module branch_pred_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    logic clk = 0;
    logic n_rst = 0;
    always #5 clk = !clk;
    branch_pred_if bpif();
    branch_pred DUT(clk, n_rst, bpif);
    branch_fetch_t requests;
    branch_feedback_t feedback;
    int checks = 0;
    localparam int ENTRIES = 1 << BTB_INDEX_W;
    localparam word_t ALIAS_STRIDE = word_t'(ENTRIES * 4);

    assign bpif.fetch = requests;
    assign bpif.feedback = feedback;

    function automatic word_t conditional_branch(input int offset);
        logic [12:0] displacement;
        displacement = 13'(offset);
        // beq x0,x0,offset
        return {displacement[12], displacement[10:5], 5'd0, 5'd0, 3'b000,
            displacement[4:1], displacement[11], 7'b1100011};
    endfunction

    function automatic word_t jump(input int offset);
        logic [20:0] displacement;
        displacement = 21'(offset);
        // jal x0,offset
        return {displacement[20], displacement[10:1], displacement[11],
            displacement[19:12], 5'd0, 7'b1101111};
    endfunction

    // c.j offset, or c.jal offset with link. The upper half holds the next
    // instruction's bits, all ones here.
    function automatic word_t compressed_jump(input int offset, input logic link);
        logic [11:0] displacement;
        displacement = 12'(offset);
        return {16'hffff, link ? 3'b001 : 3'b101, displacement[11], displacement[4],
            displacement[9:8], displacement[10], displacement[6], displacement[7],
            displacement[3:1], displacement[5], 2'b01};
    endfunction

    // c.beqz x8,offset, or c.bnez x8,offset with invert
    function automatic word_t compressed_branch(input int offset, input logic invert);
        logic [8:0] displacement;
        displacement = 9'(offset);
        return {16'hffff, 2'b11, invert, displacement[8], displacement[4:3], 3'd0,
            displacement[7:6], displacement[2:1], displacement[5], 2'b01};
    endfunction

    task automatic expect_prediction(input word_t pc,
        input word_t instruction,
        input pcSRC_t action,
        input word_t target);
        requests.pc = pc;
        requests.instruction.raw = instruction;
        #1;
        assert (bpif.prediction.action === action &&
            (action != BRANCH || bpif.prediction.target === target))
        else begin
            $fatal(1, "Prediction PC=%08x instruction=%08x action=%x target=%08x expected=%x/%08x",
                pc, instruction, bpif.prediction.action, bpif.prediction.target, action, target);
        end

        checks++;
    endtask

    task automatic expect_state(input word_t pc,
        input logic tracked,
        input bht_path_t path);
        assert (DUT.bht[pc[BHT_INDEX_W+1:2]].tracked === tracked &&
            DUT.bht[pc[BHT_INDEX_W+1:2]].path === path)
        else begin
            $fatal(1, "Training state PC=%08x expected tracked=%b path=%x", pc, tracked, path);
        end

        checks++;
    endtask

    // One edge captures the feedback; the following edge trains the table.
    task automatic train(input word_t pc,
        input word_t target,
        input pcSRC_t action,
        input opcode_t opcode = BTYPE,
        input logic enable = 1'b1);
        @(negedge clk);
        feedback = '{enable:enable, pc:pc, target:target, opcode:opcode, action:action};
        @(negedge clk);
        feedback = '0;
        @(posedge clk);
        #1;
    endtask

    // Clear the tables between cases with an asynchronous reset pulse.
    task automatic reset_tables();
        @(negedge clk);
        n_rst = 0;
        #1;
        n_rst = 1;
    endtask

    task automatic check_configuration();
        pcSRC_t taken;
        pcSRC_t forward;
        word_t alias_pc;
        word_t alias_target;
        word_t trained_target;
        taken = PREDICTOR == "none" ? CONTINUE : BRANCH;
        forward = PREDICTOR == "always_taken" ? BRANCH : CONTINUE;
        alias_pc = ALIAS_STRIDE;
        alias_target = BTB == "untagged" ? 32'h1000 : alias_pc - 16;
        trained_target = BTB == "off" ? 32'hfffffff0 : 32'h1000;
        expect_prediction(0, conditional_branch(-16), taken, 32'hfffffff0);
        expect_prediction(0, conditional_branch(12), forward, 12);
        expect_prediction(0, conditional_branch(0), forward, 0);
        expect_prediction(0, jump(8), taken, 8);
        expect_prediction(0, 32'h00000013, CONTINUE, 0); // addi x0,x0,0
        expect_prediction(0, 32'h00000067, CONTINUE, 0); // jalr x0,0(x0)
        if (C_EXTENSION) begin
            expect_prediction(2, compressed_branch(-8, 1'b0), taken, 32'hfffffffa);
            expect_prediction(2, compressed_branch(8, 1'b1), forward, 10);
            expect_prediction(2, compressed_jump(8, 1'b1), taken, 10);
        end

        // Deliberately vary the decoded offset to distinguish a saved target
        // from the immediate on a miss. A tagged hit must match the parcel.
        train(0, 32'h1000, BRANCH, BTYPE, 1'b0);
        expect_prediction(0, conditional_branch(-16), taken, 32'hfffffff0);
        train(0, 32'h1000, BRANCH);
        expect_prediction(0, conditional_branch(-16), taken, trained_target);
        expect_prediction(alias_pc, conditional_branch(-16), taken, alias_target);
        if (C_EXTENSION) begin
            expect_prediction(2, compressed_jump(8, 1'b0), taken, BTB == "untagged" ? 32'h1000 : 10);
        end
        if (PREDICTOR == "bimodal") begin
            expect_prediction(0, conditional_branch(12), BRANCH, BTB == "off" ? 12 : 32'h1000);
            expect_state(0, 1'b1, TAKE_W);
            for (int step = 1; step <= (1 << (BHT_COUNTER_BITS - 1)); step++) begin
                train(0, 32'h1000, BRANCH);
                expect_state(0, 1'b1, step == int'(TAKE_W) ? TAKE_S : TAKE_W + bht_path_t'(step));
            end
            for (int step = 1; step <= (1 << BHT_COUNTER_BITS); step++) begin
                train(0, 32'h1000, CONTINUE);
                expect_state(0, 1'b1, step > int'(TAKE_S) ? STAY_S : TAKE_S - bht_path_t'(step));
            end
            expect_prediction(0, conditional_branch(-16), CONTINUE, 0);
            train(4 * ((1 << BHT_INDEX_W) - 1), 32'h2000, CONTINUE);
            expect_state(4 * ((1 << BHT_INDEX_W) - 1), 1'b1, STAY_W);
        end
        else begin
            expect_prediction(0, conditional_branch(12), forward, BTB == "off" ? 12 : 32'h1000);
            train(0, 32'h1000, CONTINUE);
            expect_prediction(0, conditional_branch(12), forward, BTB == "off" ? 12 : 32'h1000);
            expect_prediction(0, conditional_branch(-16), taken, trained_target);
        end
        reset_tables();
        expect_prediction(0, conditional_branch(-16), taken, 32'hfffffff0);
    endtask

    task automatic check_default_tables();
        // Each index begins untracked; static direction and targets use this fetch.
        for (int index = 0; index < ENTRIES; index++) begin
            word_t address;
            address = word_t'(index * 4);
            expect_state(address, 1'b0, STAY_S);
            expect_prediction(address, conditional_branch(-16), BRANCH, address - 32'd16);
            expect_prediction(address, conditional_branch(12), CONTINUE, 0);
            expect_prediction(address, jump(2052), BRANCH, address + 32'd2052);
            expect_prediction(address, jump(-2052), BRANCH, address - 32'd2052);
            expect_prediction(address, 32'h00000067, CONTINUE, 0); // jalr x0,0(x0)
            expect_prediction(address, 32'h00000013, CONTINUE, 0); // addi x0,x0,0
        end
        expect_prediction(32'h80001000, conditional_branch(-4096), BRANCH, 32'h80000000);
        expect_prediction(32'h80001000, conditional_branch(-2050), BRANCH, 32'h800007fe);
        expect_prediction(32'h80001000, jump(-1048576), BRANCH, 32'h7ff01000);
        expect_prediction(32'h80001000, jump(1048574), BRANCH, 32'h80100ffe);

        // A parcel uses its own offset format and sign, at either PC alignment.
        if (C_EXTENSION) begin
            expect_prediction(32'h80001002, compressed_jump(-2048, 1'b0), BRANCH, 32'h80000802);
            expect_prediction(32'h80001002, compressed_jump(2046, 1'b1), BRANCH, 32'h80001800);
            expect_prediction(32'h80001000, compressed_jump(-1366, 1'b1), BRANCH, 32'h80000aaa);
            expect_prediction(32'h80001000, compressed_branch(-256, 1'b0), BRANCH, 32'h80000f00);
            expect_prediction(32'h80001002, compressed_branch(-86, 1'b1), BRANCH, 32'h80000fac);
            expect_prediction(32'h80001000, compressed_branch(254, 1'b0), CONTINUE, 0);
            expect_prediction(32'h80001000, 32'hffff0001, CONTINUE, 0); // c.nop
        end
        else begin
            // Without C, a quadrant-1 word is neither BTYPE nor JAL.
            expect_prediction(32'h80001000, compressed_jump(-2048, 1'b0), CONTINUE, 0);
            expect_prediction(32'h80001000, compressed_jump(-1366, 1'b1), CONTINUE, 0);
            expect_prediction(32'h80001000, compressed_branch(-256, 1'b0), CONTINUE, 0);
            expect_prediction(32'h80001000, compressed_branch(-86, 1'b1), CONTINUE, 0);
        end

        train(0, 32'h1000, BRANCH, BTYPE, 1'b0);
        expect_state(0, 1'b0, STAY_S);
        train(0, 32'h1000, BRANCH, JALR);
        expect_state(0, 1'b0, STAY_S);

        // The capture edge leaves the table unchanged; the next edge trains it.
        // First taken training uses TAKE_W, then the counter crosses both ways.
        @(negedge clk);
        feedback = '{enable:1'b1, pc:0, target:32'h1000, opcode:BTYPE, action:BRANCH};
        @(negedge clk);
        feedback = '0;
        expect_state(0, 1'b0, STAY_S);
        expect_prediction(0, conditional_branch(12), CONTINUE, 0);
        @(posedge clk);
        #1;
        expect_state(0, 1'b1, TAKE_W);
        expect_prediction(0, conditional_branch(12), BRANCH, 32'h1000);
        train(0, 32'h1000, CONTINUE);
        expect_state(0, 1'b1, STAY_W);
        expect_prediction(0, conditional_branch(-16), CONTINUE, 0);
        train(0, 32'h1000, CONTINUE);
        train(0, 32'h1000, CONTINUE);
        expect_state(0, 1'b1, STAY_S);
        train(0, 32'h1000, BRANCH);
        expect_state(0, 1'b1, STAY_W);
        train(0, 32'h1000, BRANCH);
        expect_state(0, 1'b1, TAKE_W);
        train(0, 32'h1000, BRANCH);
        train(0, 32'h1000, BRANCH);
        expect_state(0, 1'b1, TAKE_S);
        train(0, 32'h1000, CONTINUE);
        expect_state(0, 1'b1, TAKE_W);

        // First untaken training uses STAY_W, including for a backward fetch.
        train(4, 32'h2000, CONTINUE);
        expect_state(4, 1'b1, STAY_W);
        expect_prediction(4, conditional_branch(-16), CONTINUE, 0);

        // PCs separated by the table span share direction and the saved target.
        expect_prediction(ALIAS_STRIDE, conditional_branch(12), BRANCH, 32'h1000);
        train(ALIAS_STRIDE, 32'h3000, CONTINUE);
        expect_state(0, 1'b1, STAY_W);
        expect_prediction(0, jump(8), CONTINUE, 0);
        train(ALIAS_STRIDE, 32'h4000, BRANCH, JAL);
        expect_prediction(0, conditional_branch(-16), BRANCH, 32'h4000);
        expect_prediction(ALIAS_STRIDE, jump(8), BRANCH, 32'h4000);
        expect_prediction(0, 32'h00000067, CONTINUE, 0); // jalr x0,0(x0)
        if (!C_EXTENSION) begin
            // A taken entry still predicts CONTINUE for a non-BTYPE/JAL word.
            expect_prediction(0, compressed_jump(8, 1'b0), CONTINUE, 0);
            expect_prediction(0, compressed_branch(8, 1'b1), CONTINUE, 0);
        end

        // Train the highest index too; every reachable entry accepts feedback.
        for (int index = 1; index < ENTRIES; index++) begin
            word_t address;
            word_t target;
            address = word_t'(index * 4);
            target = 32'h1000 + address;
            train(address, target, BRANCH);
            expect_state(address, 1'b1, TAKE_W);
            expect_prediction(address, conditional_branch(12), BRANCH, target);
        end

        #1;
        n_rst = 0;
        #1;
        for (int index = 0; index < ENTRIES; index++) begin
            expect_state(word_t'(index * 4), 1'b0, STAY_S);
        end
        expect_prediction(0, conditional_branch(-16), BRANCH, 32'hfffffff0);

        // Feedback enabled on eight consecutive edges trains each record.
        // A forward branch predicts CONTINUE untrained, so BRANCH with the
        // saved target shows a taken record; a backward branch predicts
        // BRANCH untrained, so CONTINUE shows an untaken record. Two records
        // at index 8 and two at index 9 step their counters twice.
        begin
            branch_feedback_t burst[8];
            burst[0] = '{enable:1'b1, pc:32'h04, target:32'h5040, opcode:BTYPE, action:BRANCH};
            burst[1] = '{enable:1'b1, pc:32'h08, target:32'h5080, opcode:BTYPE, action:CONTINUE};
            burst[2] = '{enable:1'b1, pc:32'h0c, target:32'h50c0, opcode:JAL, action:BRANCH};
            burst[3] = '{enable:1'b1, pc:32'h10, target:32'h5100, opcode:BTYPE, action:CONTINUE};
            burst[4] = '{enable:1'b1, pc:32'h20, target:32'h5200, opcode:BTYPE, action:BRANCH};
            burst[5] = '{enable:1'b1, pc:32'h20, target:32'h5204, opcode:BTYPE, action:BRANCH};
            burst[6] = '{enable:1'b1, pc:32'h24, target:32'h5240, opcode:BTYPE, action:CONTINUE};
            burst[7] = '{enable:1'b1, pc:32'h24, target:32'h5244, opcode:BTYPE, action:CONTINUE};
            reset_tables();
            @(negedge clk);
            for (int record = 0; record < 8; record++) begin
                feedback = burst[record];
                @(negedge clk);
            end
            feedback = '0;
            @(posedge clk);
            #1;
            expect_prediction(32'h04, conditional_branch(12), BRANCH, 32'h5040);
            expect_prediction(32'h08, conditional_branch(-16), CONTINUE, 0);
            expect_prediction(32'h0c, conditional_branch(12), BRANCH, 32'h50c0);
            expect_prediction(32'h10, conditional_branch(-16), CONTINUE, 0);
            expect_prediction(32'h20, conditional_branch(12), BRANCH, 32'h5204);
            expect_prediction(32'h24, conditional_branch(-16), CONTINUE, 0);
            expect_state(32'h20, 1'b1, TAKE_S);
            expect_state(32'h24, 1'b1, STAY_S);

            // One opposite result leaves a strong counter's direction.
            train(32'h20, 32'h5208, CONTINUE);
            expect_prediction(32'h20, conditional_branch(12), BRANCH, 32'h5208);
            train(32'h24, 32'h5248, BRANCH);
            expect_prediction(32'h24, conditional_branch(-16), CONTINUE, 0);
        end

        if (C_EXTENSION) begin
            // Upper-parcel feedback at every entry, then lookups at the same
            // PCs: each sees its own taken direction and its target with
            // bit 1 set. c.j reports JAL and c.beqz reports BTYPE. The
            // untrained c.j target (PC+8) and c.beqz direction (forward)
            // differ from the trained ones.
            reset_tables();
            for (int index = 0; index < ENTRIES; index++) begin
                train(word_t'(index * 4 + 2), word_t'(32'h6002 + index * 32'h40), BRANCH,
                    index[0] ? BTYPE : JAL);
            end
            for (int index = 0; index < ENTRIES; index++) begin
                word_t address;
                word_t target;
                address = word_t'(index * 4 + 2);
                target = word_t'(32'h6002 + index * 32'h40);
                if (index[0]) begin
                    expect_prediction(address, compressed_branch(8, 1'b0), BRANCH, target);
                end
                else begin
                    expect_prediction(address, compressed_jump(8, 1'b0), BRANCH, target);
                end
            end

            // A lower-parcel c.jal keeps target bit 1 as well.
            reset_tables();
            train(32'h80001000, 32'h80000aaa, BRANCH, JAL);
            expect_prediction(32'h80001000, compressed_jump(8, 1'b1), BRANCH, 32'h80000aaa);
        end

    endtask

    initial begin
        requests = '0;
        feedback = '0;
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1;
        check_configuration();
        if (PREDICTOR == "bimodal" && BTB == "untagged" &&
            BHT_COUNTER_BITS == 2 && BHT_INDEX_W == 4 && BTB_INDEX_W == 4) begin
            check_default_tables();
        end
        $display("PASS: %0d predictor checks for %s with %s BTB", checks, PREDICTOR, BTB);
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "Predictor test timeout");
    end
endmodule
