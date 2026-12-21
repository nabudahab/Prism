// reset case of lsq_tb: reset in the middle of a program, then another program.
//   probe program: loads, a covered load, a burst that fills the store buffer
//     and a partly covered load, every access hitting. Run first after the
//     initial reset for reference cycles.
//   interrupted program: a store the cache loses while it reports its own
//     losses, so the LSQ's report waits, and stores behind it that wait: with
//     one buffer slot, one store; with more, two, as the first goes to the
//     cache behind the lost one; a slow ALU
//     micro-op, which lets execute push the loads behind it; a load with a
//     long read on the port; loads that wait for the buffered store. Reset
//     falls between clock edges with all of these waiting.
//   The outputs then show an empty LSQ before the next edge, and the probe
//   program repeats its reference cycles. The fixture checks its values
//   against memories filled afresh, and fails on any write, response or loss
//   report left from the interrupted program.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="reset".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
localparam int PROBE_OPS = BUFFER_SLOTS + 8;
int reference_push [PROBE_OPS]; // cycles from the start of the program
int reference_commit [PROBE_OPS];
int reference_drained;

task automatic run_probe_program();
    for (int k = 0; k < 3; k++) begin
        pending_ops.push_back(make_op(OP_LOAD, k, RAM + word_t'(4 * k), ACCESS_WORD, 1'b0, '0, 0, -1));
    end
    pending_ops.push_back(make_op(OP_STORE, 3, RAM + 32'd16, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 4, RAM + 32'd16, ACCESS_WORD, 1'b0, '0, 0, -1));
    for (int k = 0; k < BUFFER_SLOTS + 1; k++) begin
        pending_ops.push_back(make_op(OP_STORE, 5 + k, RAM + 32'd32 + word_t'(4 * (k % 8)), ACCESS_WORD, 1'b0,
            32'($urandom), 0, -1));
    end
    pending_ops.push_back(make_op(OP_STORE, PROBE_OPS - 2, RAM + 32'd21, ACCESS_BYTE, 1'b0, 32'($urandom), 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, PROBE_OPS - 1, RAM + 32'd20, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
endtask

initial begin : run_case
    start_case(2000);
    run_probe_program();
    for (int k = 0; k < PROBE_OPS; k++) begin
        reference_push[k] = push_at[k] - case_start;
        reference_commit[k] = commit_at[k] - case_start;
    end
    reference_drained = drained_since - case_start;
    check_memory();

    start_case(2000);
    reports_after_fault = 1000;
    slow_read_address = RAM + 32'd4;
    slow_read_cycles = 1000;
    pending_ops.push_back(make_op(OP_STORE, -1, FAULT_LINE + 32'd0, ACCESS_WORD, 1'b0, 32'h35363738, 0, -1));
    pending_ops.push_back(make_op(OP_STORE, -1, RAM + 32'd0, ACCESS_BYTE, 1'b0, 32'(~ref_ram[0]), 0, -1));
    if (BUFFER_SLOTS >= 2) begin
        pending_ops.push_back(make_op(OP_STORE, -1, RAM + 32'd0, ACCESS_BYTE, 1'b0, 32'(~ref_ram[0]), 0, -1));
    end
    pending_ops.push_back(make_op(OP_ALU, -1, '0, ACCESS_WORD, 1'b0, '0, 1000, -1));
    pending_ops.push_back(make_op(OP_LOAD, -1, RAM + 32'd4, ACCESS_WORD, 1'b0, '0, 0, -1));
    for (int k = 0; k < 3; k++) begin
        pending_ops.push_back(make_op(OP_LOAD, -1, RAM + 32'd0, ACCESS_WORD, 1'b0, '0, 0, -1));
    end
    wait_cycle(case_start + 40);
    check(dut.request_valid != '0 && dut.transfer_valid != '0 && dut.buffer_valid != '0 && dut.port.valid &&
        dut.lost_pending, $sformatf("reset: not every queue is occupied, lost report waiting %0d: %s",
        dut.lost_pending, queue_state()));
    model_on = 1'b0;
    n_rst = 1'b0;
    #1;
    check(dut.request_valid == '0 && dut.transfer_valid == '0 && dut.buffer_valid == '0 && !dut.port.valid &&
        !dut.lost_pending, $sformatf("reset: state left under reset, lost report waiting %0d: %s", dut.lost_pending,
        queue_state()));
    check(!response.valid && !result.valid && request_ready && drained && idle,
        $sformatf("reset: outputs under reset, result %0d: %s", result.valid, queue_state()));
    check(!dcache.probe_accept && !dcache.read_enable && !dcache.write_enable, "reset: cache access under reset");

    start_case(2000);
    run_probe_program();
    for (int k = 0; k < PROBE_OPS; k++) begin
        check(push_at[k] - case_start == reference_push[k] && commit_at[k] - case_start == reference_commit[k],
            $sformatf("reset: micro-op %0d pushed %0d committed %0d cycles into the program, %0d %0d before", k,
            push_at[k] - case_start, commit_at[k] - case_start, reference_push[k], reference_commit[k]));
    end
    check(drained_since - case_start == reference_drained, $sformatf("reset: drained after %0d cycles, %0d before",
        drained_since - case_start, reference_drained));
    finish_case();
end
