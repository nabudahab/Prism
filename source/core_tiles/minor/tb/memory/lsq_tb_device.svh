// device case of lsq_tb: accesses outside installed RAM, and micro-ops behind
// a mispredicted branch.
//   wrong-stream device: idle stays high in the cycle step skips a device
//     load left on the old stream by a mispredicted branch.
//   device: device accesses behind a slow ALU micro-op start only at the
//     head; a device store behind an ALU micro-op starts after the cycle the
//     ALU micro-op commits, which has idle high, and has idle low in its
//     start cycle.
//   wrong path: micro-ops behind a mispredicted branch are discarded without
//     reaching memory or a device.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="device".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
initial begin : run_case
    start_case(20000);
    pending_ops.push_back(make_op(OP_BRANCH, 125, '0, ACCESS_WORD, 1'b0, '0, 3, -1));
    pending_ops.push_back(make_op(OP_LOAD, 126, DEVICE + 32'd4, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(commit_at.exists(126) == 0 && idle_at[commit_at[125] + 1] == 1'b1,
        "wrong-stream device: idle low in the cycle step skips the device load");

    pending_ops.push_back(make_op(OP_ALU, 30, '0, ACCESS_WORD, 1'b0, '0, 6, -1));
    pending_ops.push_back(make_op(OP_LOAD, 31, DEVICE + 32'd4, ACCESS_WORD, 1'b0, '0, 0, -1));
    pending_ops.push_back(make_op(OP_STORE, 32, DEVICE + 32'd8, ACCESS_HALF, 1'b0, 32'h1234, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 33, DEVICE + 32'd8, ACCESS_BYTE, 1'b0, '0, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 34, DEVICE_FAULT, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(commit_at.exists(31) != 0 && commit_at.exists(32) != 0 && commit_at.exists(33) != 0,
        "device: accesses did not commit");
    check(value_at[33] == 32'h34, "device: load after a device store");

    pending_ops.push_back(make_op(OP_ALU, 35, '0, ACCESS_WORD, 1'b0, '0, 4, -1));
    pending_ops.push_back(make_op(OP_STORE, 36, DEVICE, ACCESS_WORD, 1'b0, 32'h76543210, 0, -1));
    run_to_drain();
    check(first_write_at.exists(DEVICE) != 0 && first_write_at[DEVICE] - 1 > commit_at[35],
        "device: store started in the cycle its older micro-op committed");
    check(device_idle_at_start[DEVICE] == 1'b0, "device: idle high in the store's start cycle");

    pending_ops.push_back(make_op(OP_BRANCH, 50, '0, ACCESS_WORD, 1'b0, '0, 8, -1));
    pending_ops.push_back(make_op(OP_LOAD, 51, RAM + 32'd0, ACCESS_WORD, 1'b0, '0, 0, -1));
    pending_ops.push_back(make_op(OP_STORE, 52, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'hdeadbeef, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 53, DEVICE + 32'd0, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(commit_at.exists(50) != 0 && commit_at.exists(51) == 0 && commit_at.exists(52) == 0 &&
        commit_at.exists(53) == 0, "wrong path: micro-ops behind the branch committed");
    finish_case();
end
