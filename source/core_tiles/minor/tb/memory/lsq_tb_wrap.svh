// wrap case of lsq_tb: the store buffer sends two stores in one cycle, in
// every position of its ring.
//   Both memory places must empty at one edge with two stores unsent. Labels:
//   stores A 0, Y 1, Z 2, V 3 and W 4 (bytes 0 and 1 of one word), load P 5 of
//   another word and load Q 6 of V's word. A's write hits in cycle t after
//   SLOW_WRITE waits, with A and Y sent. hold is high in t+1 only:
//     t+1: step sends P, hold keeps its probe back, Y's write hits
//     t+2: the buffer sends Z, whose write hits; P takes the probe
//     t+3: P's read hits, and P and Z leave memory together
//     t+4: the buffer sends V and W (T below)
//   V's slot frees at the end of T+1 and W's, the second send, at the end of
//   T+2. Q overlaps V and W partly, so its probe comes in T+3 and it commits
//   in T+5.
//   BUFFER_SLOTS rounds of BUFFER_SLOTS + 1 stores start A one slot later each
//   time, so in one round V has the last slot and W slot 0.
// Needs five buffer slots, one for each of A, Y, Z, V and W.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="wrap".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
initial begin : run_case
    localparam int SLOW_WRITE = 12;
    localparam logic [BUFFER_SLOTS-1:0] ACROSS_WRAP = {1'b1, {(BUFFER_SLOTS - 2){1'b0}}, 1'b1};
    int store_hit; // t
    int both_sent; // T
    int wrap_rounds;

    start_case(20000);
    wrap_rounds = 0;
    slow_write_address = RAM + 32'd0;
    slow_write_cycles = SLOW_WRITE;
    for (int round = 0; round < BUFFER_SLOTS; round++) begin
        for (int k = 0; k < BUFFER_SLOTS - 4; k++) begin
            pending_ops.push_back(make_op(OP_STORE, -1, RAM + 32'd32, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
        end
        run_to_drain();
        first_write_at.delete();
        pending_ops.push_back(make_op(OP_STORE, 0, RAM + 32'd0, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
        pending_ops.push_back(make_op(OP_STORE, 1, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
        pending_ops.push_back(make_op(OP_STORE, 2, RAM + 32'd8, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
        pending_ops.push_back(make_op(OP_STORE, 3, RAM + 32'd12, ACCESS_BYTE, 1'b0, 32'($urandom), 0, -1));
        pending_ops.push_back(make_op(OP_STORE, 4, RAM + 32'd13, ACCESS_BYTE, 1'b0, 32'($urandom), 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, 5, RAM + 32'd16, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, 6, RAM + 32'd12, ACCESS_WORD, 1'b0, '0, 0, -1));
        while (first_write_at.exists(RAM + 32'd0) == 0) begin
            @(posedge clk);
            #2;
        end
        store_hit = first_write_at[RAM + 32'd0] + SLOW_WRITE;
        both_sent = store_hit + 4;
        // hold follows hold_request one cycle later.
        wait_cycle(store_hit);
        hold_request = 1'b1;
        wait_cycle(store_hit + 1);
        hold_request = 1'b0;
        wait_cycle(both_sent);
        check($countones(dut.buffer_send) == 2,
            $sformatf("wrap round %0d: buffer_send %b, two stores expected: %s", round, dut.buffer_send,
            queue_state()));
        if (dut.buffer_send == ACROSS_WRAP) begin
            check(dut.insert_slot == BUFFER_SLOTS'(2), $sformatf("wrap round %0d: slot 0 is not the youngest store",
                round));
            wrap_rounds++;
        end
        run_to_drain();
        check(buffer_count_at[both_sent + 1] == 2 && buffer_count_at[both_sent + 2] == 1 &&
            buffer_count_at[both_sent + 3] == 0,
            $sformatf("wrap round %0d: %0d %0d %0d stores left 1, 2 and 3 cycles after the sends", round,
            buffer_count_at[both_sent + 1], buffer_count_at[both_sent + 2], buffer_count_at[both_sent + 3]));
        check(first_read_at[RAM + 32'd12] == both_sent + 4 && commit_at[6] == both_sent + 5,
            $sformatf("wrap round %0d: stores sent %0d, partly covered load read %0d, committed %0d", round, both_sent,
            first_read_at[RAM + 32'd12], commit_at[6]));
    end
    check(wrap_rounds == 1, $sformatf("wrap: %0d rounds sent the last slot and slot 0 together", wrap_rounds));
    finish_case();
end
