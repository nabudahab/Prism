// Case packing of decode_tb: groups {i0,-}, {i1,i2} and {i3,-} reach decode
// while execute is blocked. When execute accepts, decode skips the empty
// lane at no cost and fills the output: {i0,i1}, then {i2,i3}
// (decode.cc:150-290 walks lanes across groups until outputWidth micro-ops).
// Instruction k has pc 4k.
// Run: make sim source/core_tiles/minor/core.toml BENCH=decode_tb
task automatic case_packing();
    int accept;
    int mark;

    reset_case("packing");
    execute_mode = 1;
    queue_group(1, '0, '0);
    queue_group(2, '0, '0);
    queue_group(1, '0, '0);
    drain_sends("packing");
    idle(2);
    mark = cycle;
    execute_mode = 0;
    idle(6);
    accept = first_accept(mark);
    expect_lane(32'h0, accept + 1, 0, "i0");
    expect_lane(32'h4, accept + 1, 1, "i1 after the empty lane");
    expect_lane(32'h8, accept + 2, 0, "i2");
    expect_lane(32'hc, accept + 2, 1, "i3");
endtask
