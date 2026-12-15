// Case random of decode_tb: groups of one to IN_LANES instructions, fetch2 send
// rates of 30-100% and execute acceptance of 10-100%, in phases of
// PHASE_CYCLES. The model comparison is the check; the case also requires
// that a full buffer released a slot to fetch2 in the same cycle and that a
// lane index was held while execute was blocked, which takes a group that
// the output lanes do not finish.
// Run: make sim source/core_tiles/minor/core.toml BENCH=decode_tb
localparam int PHASES = 10;
localparam int PHASE_CYCLES = 2000;
localparam bit SPLITS = IN_LANES > 1 && (OUT_LANES < IN_LANES || CAPACITY > 1);

task automatic case_random();
    reset_case("random");
    execute_mode = 2;
    for (int phase = 0; phase < PHASES; phase++) begin
        send_percent = $urandom_range(30, 100);
        execute_percent = phase == 0 ? 100 : $urandom_range(10, 100);
        for (int group = 0; group < PHASE_CYCLES; group++) begin
            queue_group($urandom_range(1, IN_LANES), stream_t'($urandom()), prediction_t'($urandom()));
        end
        for (int wait_cycles = 0; wait_cycles < PHASE_CYCLES && send_count != 0; wait_cycles++) begin
            idle(1);
        end
        send_queue.delete();
        send_count = 0;
    end
    idle(20);
    $display("decode_tb random: %0d micro-ops, %0d reservations, %0d same-cycle releases of a full buffer, %0d blocked cycles holding a lane index",
        out_log.size(), reserve_cycles.size(), full_releases, held_index_cycles);
    if (full_releases === 0 || (SPLITS && held_index_cycles === 0)) begin
        fail("a random-run event did not occur");
    end
endtask
