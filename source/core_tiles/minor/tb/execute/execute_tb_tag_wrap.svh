// tag_wrap case of execute_tb: two writers of one register whose tags are the
// last tag and tag 0.
//
// Program: lead micro-ops, addi x5, 11 and addi x5, 22, then their consumers
// addi x6, x5 and, a cycle later, addi x7, x5. The lead is ADDIs and, with M, a
// DIV as its last micro-op [FIRST_WRITER], on whose result the older writer
// waits while the younger one arrives, so that the two issue together with
// one-wide groups too, if the input buffer holds both. The first consumer
// arrives gap cycles after the older writer issues. lead runs from two tags
// ahead of the wrap to two behind it and gap over the cycles up to the writers'
// retirement and beyond, so that a consumer takes x5 from a result bus, from
// the result RAM and from the register file.
// Checked by the commit records: both consumers use the younger writer's
// value. Some run must retire the two writers, tags 2**TAG_W - 1 and 0, in the
// cycle the first consumer issues, and issue the second one after it.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
localparam int WRAP_TAGS = 1 << TAG_W;
localparam int FIRST_WRITER = 2 * WRAP_TAGS + 20; // every lead ADDI has retired by then
// In cycles from the DIV's issue: when the older writer issues, which is when
// it arrives if INT_SRC_LAT covers the DIV, and when the writers can retire,
// which takes the DIV's result.
localparam int WRITER_ISSUES = M_EXTENSION ? larger(DIV_OP_LAT - INT_SRC_LAT, 1) : 1;
localparam int WRITER_RETIRES = larger(WRITER_ISSUES + INT_OP_LAT, M_EXTENSION ? DIV_OP_LAT + 1 : 0);

task automatic run_tag_wrap();
    uop_t ops [$];
    word_t older;
    word_t younger;
    word_t first;
    word_t second;
    int meetings; // runs with the meeting the header describes

    meetings = 0;
    for (int lead = WRAP_TAGS - 3; lead <= WRAP_TAGS + 1; lead++) begin
        for (int gap = 1; gap <= WRITER_RETIRES - WRITER_ISSUES + 2; gap++) begin
            ops = {};
            for (int i = 0; i < lead - 1; i++) begin
                ops.push_back(alu_ri(ALU_ADD, 10 + i % 4, 0, word_t'(i)));
            end
            ops.push_back(M_EXTENSION ? divide(REM_UNSIGNED, 9, 0, 0) : alu_ri(ALU_ADD, 9, 0, 32'd0));
            older = pc_at(lead);
            younger = pc_at(lead + 1);
            first = pc_at(lead + 2);
            second = pc_at(lead + 3);
            ops.push_back(alu_ri(ALU_ADD, 5, M_EXTENSION ? 9 : 0, 32'd11));
            ops.push_back(alu_ri(ALU_ADD, 5, 0, 32'd22));
            ops.push_back(alu_ri(ALU_ADD, 6, 5, 32'd1));
            ops.push_back(alu_ri(ALU_ADD, 7, 5, 32'd2));

            clear_program();
            foreach (ops[i]) begin
                place(pc_at(i), ops[i]);
            end
            arrive_at[pc_at(lead - 1)] = FIRST_WRITER;
            arrive_at[older] = FIRST_WRITER + 1;
            arrive_at[first] = FIRST_WRITER + WRITER_ISSUES + gap;
            arrive_at[second] = FIRST_WRITER + WRITER_ISSUES + gap + 1;
            start_program();
            run_until(pc_at(ops.size()), $sformatf("tag wrap %0d.%0d", lead, gap));
            if (issue_tag[older] == tag_t'(WRAP_TAGS - 1) && issue_tag[younger] == '0 &&
                    commit_cycle[older] == commit_cycle[younger] && issue_cycle[first] == commit_cycle[younger] &&
                    issue_cycle[second] > commit_cycle[younger]) begin
                meetings++;
            end
        end
    end
    expect_coverage("tag wrap, both writers retire as a consumer issues", meetings, INT_UNITS > 1 && ISSUE_LIMIT == 2 &&
        COMMIT_LIMIT == 2 && (WIDTH == 2 || (WRITER_ISSUES >= 2 && EXECUTE_INPUT_BUFFER >= 2)),
        "two integer units, ISSUE_LIMIT and COMMIT_LIMIT 2, and with one-wide groups two buffered groups and a DIV two cycles longer than INT_SRC_LAT");
endtask
