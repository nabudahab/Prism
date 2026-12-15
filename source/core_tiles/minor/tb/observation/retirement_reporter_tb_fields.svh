// fields case of retirement_reporter_tb: rd, memory and trap normalization.
// The first two pairs share a cycle when LANES allows it.
// Included by retirement_reporter_tb_fixture (retirement_reporter_tb.sv) with
// CASE="fields".
// Run: make sim source/core_tiles/minor/core.toml BENCH=retirement_reporter_tb
initial begin : run_case
    commit_record_t record;

    start_case();

    // An x0 destination carries no rd fields; memory bytes stay inside
    // their masks; a record without memory carries no memory fields.
    record = instruction_at(32'h200);
    record.rd = 5'd0;
    record.rd_value = 32'hFFFF_FFFF;
    record.read_mask = 4'b1111;
    record.memory_address = 32'h1234;
    publish_pair(record, store_at(32'h204), 32'h200, 32'h204);
    if (first_entry.rd_write || first_entry.rd !== '0 || first_entry.rd_value !== '0 ||
        first_entry.memory_completed || first_entry.read_mask !== '0 || first_entry.memory_address !== '0) begin
        fail("x0 record not normalized");
    end
    check_store(second_entry, 32'h204);

    // Trap records: an illegal instruction keeps its encoding and drops
    // rd/memory effects; an interrupt uses encoding zero and an aligned pc.
    record = instruction_at(32'h300);
    record.trap = 1'b1;
    record.cause = 32'h0000_0002;
    record.pc_after = 32'h400;
    record.memory = 1'b1;
    record.write_mask = 4'b1111;
    publish_pair(record, interrupt_at(32'h401), 32'h300, aligned_pc(32'h401));
    if (!first_entry.trap || first_entry.cause !== 32'h2 || first_entry.instruction !== 32'h0010_0093 ||
        first_entry.pc_after !== 32'h400 || first_entry.rd_write || first_entry.rd_value !== '0 ||
        first_entry.memory_completed || first_entry.write_mask !== '0) begin
        fail("exception record not normalized");
    end
    check_interrupt(second_entry);
    // An instruction access fault has no encoding either.
    commits[0] = instruction_at(32'h500);
    commits[0].trap = 1'b1;
    commits[0].cause = 32'h0000_0001;
    publish();
    if (report.retired[0].instruction !== '0) begin
        fail("fetch fault record carries an encoding");
    end
    expect_lane(0, 32'h500);

    finish_case();
end
