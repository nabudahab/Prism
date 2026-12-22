// frontend_tb case credit: sequential 32-bit instructions with
// execute_can_reserve from the bench's model of execute's input buffer
// (EXECUTE_INPUT_BUFFER groups). Without pops the buffer fills and no group
// arrives for 8 cycles; one popped group lets exactly one group of
// EXECUTE_INPUT_WIDTH instructions through, arriving in the next cycle; then
// the buffer drains every cycle and the program completes.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

task automatic case_credit();
    localparam int INSTRUCTIONS = EXECUTE_INPUT_WIDTH * (EXECUTE_INPUT_BUFFER + 13);
    int waited;
    int arrived;
    int released;

    reset_case("credit", 1'b1);
    org(32'h0);
    for (int index = 0; index < INSTRUCTIONS; index++) begin
        put32(rv_addi(1, 1, 1)); // addi x1, x1, 1
    end
    done_pc = here;
    put32(rv_addi(0, 0, 0)); // done: nop
    credit_mode = 1'b1;
    start_run();
    waited = 0;
    while (credit_stored < EXECUTE_INPUT_BUFFER) begin
        @(negedge clk);
        waited++;
        if (waited > 4 * EXECUTE_INPUT_BUFFER + 22) begin
            fail("execute's input buffer never filled");
        end
    end
    arrived = arrival_log.size();
    repeat (8) @(negedge clk);
    if (arrival_log.size() !== arrived) begin
        fail($sformatf("%0d instructions arrived while execute's input buffer was full", arrival_log.size() - arrived));
    end
    released = cycle;
    credit_pops = 1;
    @(negedge clk);
    credit_pops = 0;
    repeat (8) @(negedge clk);
    if (arrival_log.size() !== arrived + EXECUTE_INPUT_WIDTH) begin
        fail($sformatf("%0d instructions arrived after one released slot, expected %0d", arrival_log.size() - arrived,
            EXECUTE_INPUT_WIDTH));
    end
    for (int index = arrived; index < arrived + EXECUTE_INPUT_WIDTH; index++) begin
        if (arrival_log[index].cycle !== released + 1) begin
            fail($sformatf("instruction %h arrived in cycle %0d, the slot was released in cycle %0d",
                arrival_log[index].pc, arrival_log[index].cycle, released));
        end
    end
    credit_drain = 1'b1;
    finish_run();
    expect_register(1, INSTRUCTIONS);
endtask
