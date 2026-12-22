// Case credit of fetch2_tb: with decode blocked, fetch1 may reserve exactly
// FETCH2_INPUT_BUFFER slots (gem5 Fetch1 sends a line only after reserving
// space in fetch2's input buffer, fetch1.cc:648-660 with
// Fetch2::canInsert via nextStageReserve). When decode accepts again, the
// last group of the head line's two 32-bit instructions uses it up, and can_reserve is
// high in that cycle: the slot freed by this cycle's pop is reservable at
// once (gem5's Pipeline::evaluate runs fetch2 before fetch1, pipeline.cc,
// so fetch1 sees this cycle's pops). Lines of 0x100.. hold two addi each.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
task automatic case_credit();
    localparam int GROUPS_PER_LINE = 2 / LANES;
    int first_send;
    int last_send;
    int found;

    reset_case("credit");
    org(32'h100);
    repeat (16) begin
        put32(rv_addi(1, 1, 1));
    end
    decode_mode = 1;
    start_source(32'h100);
    idle(SPACING * CAPACITY + 16);
    if (reserves !== CAPACITY || send_cycles.size() !== 0) begin
        fail($sformatf("%0d reservations and %0d groups with decode blocked; expected %0d and 0", reserves,
            send_cycles.size(), CAPACITY));
    end
    decode_mode = 0;
    idle(4);
    source_enable = 1'b0;
    idle(10);
    first_send = send_cycles[0];
    last_send = send_cycles[GROUPS_PER_LINE - 1];
    found = 0;
    foreach (reserve_cycles[index]) begin
        if (reserve_cycles[index] == last_send) begin
            found = 1;
        end
    end
    if (found === 0) begin
        fail($sformatf("no reservation in cycle %0d, when a group popped a full buffer's head line",
            last_send));
    end
    expect_order(32'h100, 0, first_send + 1, 0, "first group after the block");
    expect_order(32'h104, 0, first_send + 1, 1, "first group after the block");
endtask
