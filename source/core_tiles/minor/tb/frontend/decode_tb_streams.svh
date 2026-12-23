// Case streams of decode_tb: groups carry streams 0, 1, 0, 2 and changing
// prediction numbers. Decode has no branch input and passes every one
// unchanged and in order (gem5 Decode checks no stream; Execute discards an
// old stream's instructions); the model comparison checks the fields.
// Run: make sim source/core_tiles/minor/core.toml BENCH=decode_tb
task automatic case_streams();
    localparam int INSTRUCTIONS = 3 * IN_LANES + 1;

    reset_case("streams");
    queue_group(IN_LANES, 4'd0, 4'd0);
    queue_group(1, 4'd1, 4'd0);
    queue_group(IN_LANES, 4'd0, 4'd3);
    queue_group(IN_LANES, 4'd2, 4'd1);
    drain_sends("streams");
    idle(INSTRUCTIONS + 2);
    if (out_log.size() !== INSTRUCTIONS) begin
        fail($sformatf("%0d of %0d micro-ops left decode", out_log.size(), INSTRUCTIONS));
    end
    foreach (out_log[index]) begin
        if (out_log[index].pc !== word_t'(index) << 2) begin
            fail($sformatf("micro-op %0d has pc %h", index, out_log[index].pc));
        end
    end
endtask
