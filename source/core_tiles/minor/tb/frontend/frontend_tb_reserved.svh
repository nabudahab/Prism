// frontend_tb case reserved: the parcel 0x8002, c.jr with rs1 = x0, is a
// reserved encoding that traps as an illegal instruction. gem5 decodes it as a
// control transfer, so fetch2 predicts it and it takes a record (gem5
// Fetch2::predictBranch, fetch2.cc:191-200). Expected outcome counts are
// derived from gem5's rules by hand.
// - dropped: the parcel follows a c.ebreak, so it is fetched on every visit to
//   the trap and never executes. Its record, predicted not taken, stays until
//   the taken outcome of the handler's jump commits it, which lowers the
//   counter it shares with the branch at 0x104, ALIAS bytes below, from 2 to
//   1. The third execution of that branch is predicted not taken; without the
//   record its counter is at 2 and it is predicted taken.
// - executed: a loop traps on the parcel three times. The first trap is
//   unpredicted and writes the handler's address to the BTB; the others find
//   it there and change no stream.
// The counts hold for every BRANCH_DELAY: each visit to 0x104 that they count
// starts after the stream change or trap that trains its prediction has
// resolved, and a longer wrong path adds only records that their own branch
// squashes.
// Every branch and jump takes a counter of its own in a table of 32, and the
// branch at 0x104 a BTB entry of its own in one of 8.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb
localparam word_t C_EBREAK = 32'h9002;
localparam word_t C_JR_ZERO = 32'h8002;

task automatic load_dropped();
    word_t parcel;

    parcel = 32'h104 + ALIAS;
    org(32'h0);
    put16(rvc_li(8, 2)); // 0x000 c.li x8, 2
    put32(rv_jal(0, 32'h104 - here)); // 0x002 jal x0, 0x104
    org(32'h104);
    put32(rv_branch(3'b000, 0, 0, 32'h190 - 32'h104)); // 0x104 beq x0, x0, 0x190
    org(32'h190);
    put16(rvc_addi(8, -1)); // 0x190 c.addi x8, -1
    put32(rv_branch(3'b100, 0, 8, 32'h104 - 32'h192)); // 0x192 blt x0, x8, 0x104
    put32(rv_branch(3'b100, 8, 0, 32'h1a0 - 32'h196)); // 0x196 blt x8, x0, done
    put32(rv_jal(0, parcel - 2 - 32'h19a)); // 0x19a jal x0, to the c.ebreak
    org(32'h1a0);
    done_pc = here;
    put32(rv_addi(0, 0, 0)); // 0x1a0 done: nop
    org(parcel - 2);
    put16(C_EBREAK[15:0]);
    put16(C_JR_ZERO[15:0]);
    org(TRAP_VECTOR);
    put32(rv_jal(0, 32'h104 - TRAP_VECTOR)); // 0x700 jal x0, 0x104
endtask

task automatic load_executed();
    org(32'h0);
    put16(rvc_li(8, 3)); // 0x000 c.li x8, 3
    put32(rv_jal(0, 32'h104 - here)); // 0x002 jal x0, 0x104
    org(32'h104);
    put16(C_JR_ZERO[15:0]);
    org(TRAP_VECTOR);
    put16(rvc_addi(8, -1)); // 0x700 c.addi x8, -1
    put32(rv_branch(3'b100, 0, 8, 32'h104 - 32'h702)); // 0x702 blt x0, x8, 0x104
    done_pc = here;
    put32(rv_addi(0, 0, 0)); // 0x706 done: nop
endtask

task automatic case_reserved();
    reset_case("reserved dropped", 1'b1);
    load_dropped();
    check_outcomes = 1'b1;
    run_case();
    expect_outcomes(32'h104, 3, 0, 0, 0);

    reset_case("reserved executed", 1'b1);
    load_executed();
    check_outcomes = 1'b1;
    run_case();
    expect_outcomes(32'h104, 1, 2, 0, 0);
endtask
