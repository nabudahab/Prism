// Case random of fetch2_tb: random RV32IC programs over the whole memory, with
// the execute stub resolving every control instruction and fault, random
// interrupts, line latencies of 0-3 cycles with occasional 8-cycle waits,
// gaps in fetch1's requests and decode backpressure. Each phase of
// PHASE_CYCLES draws new rates and, every other phase, a new program. The
// model comparison is the check; the case also requires that taken
// predictions, faults, straddling instructions and, with more than one buffer
// line, drops of older-prediction lines while decode is blocked all occurred.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
localparam int PHASES = 12;
localparam int PHASE_CYCLES = 2500;

task automatic case_random();
    int lanes_out;
    int faults_out;
    int straddles_out;

    reset_case("random");
    auto_execute = 1'b1;
    for (int phase = 0; phase < PHASES; phase++) begin
        if (phase % 2 == 0) begin
            // A program change keeps fetch2 and its predictor; the stream
            // change below refetches.
            random_program();
        end
        interrupt_percent = $urandom_range(0, 10);
        decode_mode = phase == 0 ? 0 : 2;
        decode_percent = $urandom_range(30, 100);
        source_percent = $urandom_range(60, 100);
        source_latency_max = phase < 2 ? 0 : 3;
        source_long_percent = phase < 2 ? 0 : 3;
        if (phase == 0) begin
            start_source(32'h0);
        end
        else begin
            trap_entry();
        end
        idle(PHASE_CYCLES);
    end
    foreach (out_log[index]) begin
        lanes_out++;
        faults_out = faults_out + int'(out_log[index].lane.access_fault);
        straddles_out = straddles_out + int'(!out_log[index].lane.compressed && out_log[index].lane.pc[2:1] == 2'b11);
    end
    $display("fetch2_tb random: %0d instructions, %0d taken predictions, %0d faults, %0d straddling, %0d outcomes, %0d older-prediction drops (%0d while blocked)",
        lanes_out, taken_predictions, faults_out, straddles_out, outcomes, drops, blocked_drops);
    if (CAPACITY == 1) begin
        $display("SKIP fetch2_tb random: drops while decode is blocked, which a one-line buffer never holds");
    end
    if (taken_predictions === 0 || faults_out === 0 || straddles_out === 0 ||
            (CAPACITY > 1 && blocked_drops === 0)) begin
        fail("a random-run event did not occur");
    end
endtask
