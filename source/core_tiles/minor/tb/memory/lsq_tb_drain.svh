// drain case of lsq_tb, with every cache access hitting but one slow write.
//   drain under hold: hold rises with two loads sent in gem5's model but kept
//     from the cache and a committed store waiting for a slow write; drained
//     still rises, with both loads queued.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="drain".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
initial begin : run_case
    start_case(20000);
    slow_write_address = RAM + 32'd4;
    slow_write_cycles = 8;
    pending_ops.push_back(make_op(OP_ALU, 80, '0, ACCESS_WORD, 1'b0, '0, 6, -1));
    pending_ops.push_back(make_op(OP_STORE, 81, RAM + 32'd0, ACCESS_WORD, 1'b0, 32'h15161718, 0, -1));
    pending_ops.push_back(make_op(OP_STORE, 82, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'h191a1b1c, 0, -1));
    pending_ops.push_back(make_op(OP_ALU, 83, '0, ACCESS_WORD, 1'b0, '0, 60, -1));
    pending_ops.push_back(make_op(OP_LOAD, 84, RAM + 32'd8, ACCESS_WORD, 1'b0, '0, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 85, RAM + 32'd12, ACCESS_WORD, 1'b0, '0, 0, -1));
    while (push_at.exists(85) == 0) begin
        @(posedge clk);
    end
    hold_request = 1'b1;
    for (int k = 0; k < 40 && !(hold && drained); k++) begin
        @(posedge clk);
        #2;
    end
    check(hold && drained, $sformatf("drain under hold: drained low after 40 cycles: %s", queue_state()));
    if (REQUESTS == 1 && TRANSFERS == 2 && BUFFER_SLOTS >= 2) begin
        check($countones(dut.transfer_valid) == 2, "drain under hold: the two loads are not both queued");
    end
    hold_request = 1'b0;
    slow_write_cycles = 0;
    run_to_drain();
    finish_case();
end
