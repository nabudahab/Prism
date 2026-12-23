// Case blocked of decode_tb: from {i0,-}, {i1,i2} the first accepted cycle
// sends {i0,i1} and leaves decode at lane 1 of {i1,i2}. Execute then blocks
// for three cycles: nothing leaves and the lane index holds (gem5 keeps
// inputIndex while blocked, decode.cc:128-140), so i2 leaves first, with i3
// from the next group, when execute accepts again.
// Run: make sim source/core_tiles/minor/core.toml BENCH=decode_tb
task automatic case_blocked();
    int accept;
    int resume;
    int mark;

    reset_case("blocked");
    execute_mode = 1;
    queue_group(1, '0, '0);
    queue_group(2, '0, '0);
    queue_group(2, '0, '0);
    drain_sends("blocked");
    idle(2);
    execute_plan.push_back(1'b1);
    execute_plan.push_back(1'b0);
    execute_plan.push_back(1'b0);
    execute_plan.push_back(1'b0);
    mark = cycle;
    execute_mode = 3;
    idle(10);
    accept = first_accept(mark);
    resume = first_accept(accept + 1);
    if (resume !== accept + 4) begin
        fail($sformatf("execute accepted in cycles %0d and %0d; the fixture expects 3 blocked cycles between",
            accept, resume));
    end
    if (held_index_cycles !== 3) begin
        fail($sformatf("%0d blocked cycles with a held lane index, expected 3", held_index_cycles));
    end
    expect_lane(32'h4, accept + 1, 1, "i1");
    expect_lane(32'h8, resume + 1, 0, "i2 after the block");
    expect_lane(32'hc, resume + 1, 1, "i3");
endtask
