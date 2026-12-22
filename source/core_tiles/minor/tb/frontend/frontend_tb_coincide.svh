// frontend_tb case coincide: a two-iteration loop. jal at 0x00c is
// unpredicted in the first iteration, which trains the BTB; beq at 0x008
// is taken to 0x040 in the second iteration, unpredicted, while fetch keeps
// predicting the jal taken to 0x004 on the wrong path. The beq's stream
// change waits in front of execute_branch until fetch2 sends one of those
// predictions, so fetch1 sees both in one cycle. It must follow execute:
// the new stream starts at 0x040 with the exact redirect latency. A longer
// BRANCH_DELAY would need the prediction's cycle in advance.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

task automatic case_coincide();
    if (BRANCH_DELAY != 1) begin
        $display("SKIP frontend_tb coincide: the fixture aligns the two redirects only at a BRANCH_DELAY of 1");
        return;
    end
    reset_case("coincide", 1'b1);
    org(32'h0);
    put32(rv_addi(5, 0, 2)); // 0x000 addi x5, x0, 2
    put32(rv_addi(5, 5, -1)); // 0x004 loop: addi x5, x5, -1
    put32(rv_branch(3'b000, 5, 0, 32'h040 - 32'h008)); // 0x008 beq x5, x0, 0x040
    put32(rv_jal(0, 32'h004 - 32'h00c)); // 0x00c jal x0, loop
    org(32'h040);
    put32(rv_addi(7, 0, 3)); // 0x040 addi x7, x0, 3
    done_pc = here;
    put32(rv_addi(0, 0, 0)); // 0x044 done: nop
    align_armed = 1'b1;
    align_pc = 32'h008;
    run_case();
    if (aligned_redirects !== 1) begin
        fail("the beq's stream change never met a taken prediction");
    end
    expect_outcomes(32'h008, 1, 0, 0, 0);
    expect_outcomes(32'h00c, 1, 0, 0, 0);
    expect_register(7, 3);
endtask
