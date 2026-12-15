// Case reset of decode_tb: the buffer memory keeps its contents through a
// reset, and decode reads a slot only after writing it again.
// With execute blocked and the buffer full, a reset empties it. One group
// then leaves in the cycle after it arrives, and a group held while execute
// is blocked leaves from the slot written after the reset; nothing from
// before the reset leaves (the pcs after it start at FIRST_NUMBER * 4).
// Run: make sim source/core_tiles/minor/core.toml BENCH=decode_tb
task automatic case_reset();
    localparam int FIRST_NUMBER = 1000;
    localparam int HELD = CAPACITY < 2 ? CAPACITY : 2; // groups buffered after the reset

    reset_case("reset");
    execute_mode = 1;
    repeat (CAPACITY) begin
        queue_group(IN_LANES, '0, '0);
    end
    idle(CAPACITY + 4);
    if (can_reserve !== 1'b0) begin
        fail("the fixture expects a full buffer before the reset");
    end

    reset_case("reset");
    number = FIRST_NUMBER;
    queue_group(1, '0, '0);
    idle(6);
    execute_mode = 1;
    repeat (HELD) begin
        queue_group(IN_LANES, '0, '0);
    end
    idle(6);
    execute_mode = 0;
    idle(6);
    if (out_log.size() !== 1 + HELD * IN_LANES) begin
        fail($sformatf("%0d micro-ops left after the reset, expected %0d", out_log.size(), 1 + HELD * IN_LANES));
    end
    foreach (out_log[index]) begin
        if (out_log[index].pc !== word_t'(FIRST_NUMBER + index) << 2) begin
            fail($sformatf("micro-op %0d after the reset has pc %h", index, out_log[index].pc));
        end
    end
endtask
