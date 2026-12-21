// defer case of lsq_tb: a cache that defers misses, with every other access
// hitting.
//   hit under miss (two transfers entries or more): behind a slow ALU micro-op, a
//     load misses and the next one, on another line, has its result first.
//   two misses: both loads are in the cache at once, and commit in order.
//   store miss: loads of other lines commit while a store waits for its line.
//   slot order (two buffer slots or more): store 30 hits and frees the slot below
//     store 31's, which misses. Store 32, to 31's word, takes that slot, and
//     load 33 of the word gets 32's value.
//   two losses (two buffer slots or more): two stores whose lines fail are each
//     reported once.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="defer".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
initial begin : run_case
    localparam int MISS = 20; // cycles a deferred access waits

    start_case(20000);
    if (TRANSFERS >= 2) begin
        slow_read_address = RAM + 32'd0;
        slow_read_cycles = MISS;
        pending_ops.push_back(make_op(OP_ALU, 0, '0, ACCESS_WORD, 1'b0, '0, 6, -1));
        pending_ops.push_back(make_op(OP_LOAD, 1, RAM + 32'd0, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, 2, RAM + 32'd16, ACCESS_WORD, 1'b0, '0, 0, -1));
        run_to_drain();
        check(result_at[2] < result_at[1] && result_at[2] == first_read_at[RAM + 32'd16] &&
            result_at[1] > first_read_at[RAM + 32'd0] + MISS && commit_at[1] == result_at[1] + 1 &&
            commit_at[2] == commit_at[1] + 1,
            $sformatf("hit under miss: results %0d %0d, committed %0d %0d", result_at[1], result_at[2], commit_at[1],
            commit_at[2]));

        miss_percent = 100;
        miss_delay = 4;
        pending_ops.push_back(make_op(OP_ALU, 10, '0, ACCESS_WORD, 1'b0, '0, 6, -1));
        pending_ops.push_back(make_op(OP_LOAD, 11, RAM + 32'd0, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, 12, RAM + 32'd32, ACCESS_WORD, 1'b0, '0, 0, -1));
        run_to_drain();
        check(first_read_at[RAM + 32'd32] < result_at[11] && deferred_pairs != 0,
            $sformatf("two misses: second read %0d, first result %0d", first_read_at[RAM + 32'd32], result_at[11]));
        miss_percent = 0;
    end
    else begin
        $display("SKIP lsq_tb trial %0d defer, load misses: needs TRANSFERS >= 2, has %0d", TRIAL, TRANSFERS);
    end

    slow_read_cycles = 0;
    slow_write_address = RAM + 32'd4;
    slow_write_cycles = MISS;
    pending_ops.push_back(make_op(OP_STORE, 20, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'h41424344, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 21, RAM + 32'd20, ACCESS_WORD, 1'b0, '0, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 22, RAM + 32'd36, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(commit_at[22] < first_write_at[RAM + 32'd4] + MISS, $sformatf(
        "store miss: store sent %0d, last load committed %0d", first_write_at[RAM + 32'd4], commit_at[22]));

    if (BUFFER_SLOTS >= 2) begin
        pending_ops.push_back(make_op(OP_STORE, 30, RAM + 32'd48, ACCESS_WORD, 1'b0, 32'h45464748, 0, -1));
        pending_ops.push_back(make_op(OP_STORE, 31, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'h494a4b4c, 0, -1));
        pending_ops.push_back(make_op(OP_ALU, -1, '0, ACCESS_WORD, 1'b0, '0, 6, -1));
        pending_ops.push_back(make_op(OP_STORE, 32, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'h4d4e4f50, 0, -1));
        while (commit_at.exists(32) == 0) begin
            @(posedge clk);
            #2;
        end
        check(dut.buffer_valid[1:0] == 2'b11 && dut.buffer_younger[1][0] && !dut.buffer_younger[0][1],
            $sformatf("slot order: the younger store is not in the lower slot: %s", queue_state()));
        pending_ops.push_back(make_op(OP_LOAD, 33, RAM + 32'd4, ACCESS_WORD, 1'b0, '0, 0, -1));
        run_to_drain();
        check(value_at[33] == 32'h4d4e4f50, $sformatf("slot order: load took %08x", value_at[33]));

        miss_percent = 100;
        pending_ops.push_back(make_op(OP_STORE, 40, FAULT_LINE + 32'd0, ACCESS_WORD, 1'b0, 32'h51525354, 0, -1));
        pending_ops.push_back(make_op(OP_STORE, 41, FAULT_LINE + 32'd16, ACCESS_WORD, 1'b0, 32'h55565758, 0, -1));
        run_to_drain();
        repeat (8) @(posedge clk);
    end
    else begin
        $display("SKIP lsq_tb trial %0d defer, two stores: needs BUFFER_SLOTS >= 2, has %0d", TRIAL, BUFFER_SLOTS);
    end
    finish_case();
end
