// Case absent of fetch2_tb: line_in without valid and the data of a faulting
// line are undefined, and fetch2 stores both in buffer entries it does not
// count. Copies of fetch2 get the fixture's inputs with those bits replaced by
// zeros, ones, random values or X. Every cycle they must have the outputs,
// state and pop decisions of a copy with the inputs as they are. The
// comparisons are case equalities: a four-state simulator also finds an
// output or a state that depends on an X, and in a two-state one the X copy
// is one more arbitrary value.
// - A line whose last parcel is a compressed instruction is buffered, and the
//   slot of the next line is reserved but empty. When decode accepts, one
//   instruction leaves, the line is popped, its slot is free in the same
//   cycle, and the run continues at the next line.
// - A line that ends in a compressed instruction is buffered while decode is
//   blocked, then extracted without a successor, from each of its parcels on:
//   the last instruction ends the line beside an absent one.
// - A faulting line is buffered behind a good one while decode is blocked,
//   and a stream change empties the buffer with the faulting data in it.
// - Streams start at every parcel of a faulting line.
// - Random programs, outcomes, interrupts and backpressure.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
localparam int COPIES = 5; // the bench's own line_in, zeros, ones, random, X
localparam int RANDOM_CYCLES = 6000;

typedef struct packed {
    logic can_reserve;
    logic decode_reserve;
    fetched_group_t group; // valid lanes, each prediction field only where it has a meaning
    branch_t prediction; // zero without a prediction
    logic pop;
    logic shift;
    logic run_ends;
    logic holds_half;
} outputs_t;

typedef struct packed {
    logic [31:0] buffer_count;
    logic [31:0] used;
    logic [CAPACITY-1:0][LINE_BITS:0] lines; // counted entries: the fault bit, and the data without a fault
    logic have_pc;
    word_t pc; // of an open run
    stream_t stream;
    logic mid;
    logic [15:0] mid_parcel; // with mid
    prediction_t prediction_number;
    predictor_id_t next_id;
    logic [31:0] ras_top;
    logic [RAS_ENTRIES-1:0] ras_valid;
} state_t;

outputs_t [COPIES-1:0] outputs;
state_t [COPIES-1:0] states;
int compared; // cycles in which the copies were compared
int absent_pops; // line 0 popped with no second line
int vacant_faults; // stream changes with a buffered faulting line
logic absent_pop;
logic vacant_fault;

for (genvar fill = 0; fill < COPIES; fill++) begin : copies
    fetch_line_t filler; // the undefined bits
    fetch_line_t filled;
    fetched_group_t copy_group;
    branch_t copy_prediction;

    always @(posedge clk) begin : draw
        fetch_line_t drawn;

        case (fill)
            0, 1: begin
                drawn = '0;
            end

            2: begin
                drawn = '1;
            end

            4: begin
                drawn = 'x;
            end

            default: begin
                for (int part = 0; part <= $bits(fetch_line_t) / 32; part++) begin
                    drawn = fetch_line_t'({drawn, $urandom()});
                end
            end
        endcase
        filler <= drawn;
    end

    always_comb begin : replace
        filled = line_in;
        if (fill != 0 && !line_in.valid) begin
            filled = filler;
            filled.valid = 1'b0;
        end
        if (fill != 0 && line_in.valid && line_in.access_fault) begin
            filled.data = filler.data;
        end
    end

    fetch2 copy(
        .clk(clk),
        .n_rst(n_rst),
        .line_in(filled),
        .execute_branch(execute_branch),
        .decode_can_reserve(decode_can_reserve),
        .fetch1_reserve(fetch1_reserve),
        .fetch1_discard(fetch1_discard),
        .can_reserve(outputs[fill].can_reserve),
        .decode_reserve(outputs[fill].decode_reserve),
        .group_out(copy_group),
        .prediction_out(copy_prediction)
    );

    fetched_group_t seen_group;
    logic [CAPACITY-1:0][LINE_BITS:0] seen_lines;

    for (genvar lane = 0; lane < LANES; lane++) begin : lanes
        fetched_instruction_t seen;

        always_comb begin : observe
            seen = copy_group[lane];
            if (!seen.tried_predict) begin
                seen.predictor_id = '0;
            end
            if (!seen.predicted_taken) begin
                seen.predicted_target = '0;
            end
        end

        assign seen_group[lane] = seen.valid ? seen : '0;
    end

    for (genvar entry = 0; entry < CAPACITY; entry++) begin : entries
        logic counted;

        assign counted = entry < int'(copy.buffer_count);
        assign seen_lines[entry][LINE_BITS] = counted && copy.buffer[entry].access_fault;
        assign seen_lines[entry][LINE_BITS-1:0] = counted && !copy.buffer[entry].access_fault
            ? copy.buffer[entry].data : '0;
    end

    assign outputs[fill].group = seen_group;
    assign outputs[fill].prediction = copy_prediction.reason == BRANCH_NONE ? '0 : copy_prediction;
    assign outputs[fill].pop = copy.pop;
    assign outputs[fill].shift = copy.shift;
    assign outputs[fill].run_ends = copy.run_ends;
    assign outputs[fill].holds_half = copy.holds_half;
    assign states[fill].buffer_count = 32'(copy.buffer_count);
    assign states[fill].used = 32'(copy.used);
    assign states[fill].lines = seen_lines;
    assign states[fill].have_pc = copy.have_pc;
    assign states[fill].pc = copy.have_pc ? copy.pc : '0;
    assign states[fill].stream = copy.have_pc ? copy.stream : '0;
    assign states[fill].mid = copy.mid;
    assign states[fill].mid_parcel = copy.mid ? copy.mid_parcel : '0;
    assign states[fill].prediction_number = copy.prediction_number;
    assign states[fill].next_id = predictor_id_t'(copy.predictor.next_id);
    assign states[fill].ras_top = 32'(copy.predictor.ras_top);
    assign states[fill].ras_valid = copy.predictor.ras_valid;

    if (fill == 0) begin : events
        assign absent_pop = copy.shift && !copy.line_present[1];
        assign vacant_fault = copy.flush && int'(copy.buffer_count) > 1 && copy.buffer[CAPACITY > 1 ? 1 : 0].access_fault;
    end
end

always @(posedge clk) begin : compare
    if (n_rst) begin
        compared++;
        absent_pops = absent_pops + int'(absent_pop);
        vacant_faults = vacant_faults + int'(vacant_fault);
        for (int fill = 1; fill < COPIES; fill++) begin
            if (outputs[fill] !== outputs[0]) begin
                fail($sformatf("fill %0d changes an output or a buffer decision: pop %b shift %b run_ends %b holds_half %b can_reserve %b, expected %b %b %b %b %b",
                    fill, outputs[fill].pop, outputs[fill].shift, outputs[fill].run_ends, outputs[fill].holds_half,
                    outputs[fill].can_reserve, outputs[0].pop, outputs[0].shift, outputs[0].run_ends,
                    outputs[0].holds_half, outputs[0].can_reserve));
            end
            if (states[fill] !== states[0]) begin
                fail($sformatf("fill %0d changes the state: %0d lines, %0d used, pc %h, expected %0d, %0d, %h", fill,
                    states[fill].buffer_count, states[fill].used, states[fill].pc, states[0].buffer_count,
                    states[0].used, states[0].pc));
            end
        end
    end
end

// The last parcel of line 0x100 beside a reserved, empty slot.
task automatic pop_before_absent_line();
    fetched_group_t sent;
    int valid_lanes;

    decode_mode = 1;
    redirect(BRANCH_INTERRUPT, 32'h106);
    idle(1);
    source_latencies.push_back(0);
    source_latencies.push_back(24);
    source_enable = 1'b1;
    idle(2); // two requests
    source_enable = 1'b0;
    idle(6);
    for (int fill = 0; fill < COPIES; fill++) begin
        if (states[fill].buffer_count !== 1 || states[fill].used !== 2 || outputs[fill].can_reserve !== (CAPACITY > 2)) begin
            fail($sformatf("fill %0d: %0d lines buffered, %0d slots used, can_reserve %b; the fixture expects 1 and 2",
                fill, states[fill].buffer_count, states[fill].used, outputs[fill].can_reserve));
        end
    end
    #1; // past the edge at which decode_mode is read
    decode_mode = 0;
    idle(1);
    #1;
    for (int fill = 0; fill < COPIES; fill++) begin
        if (outputs[fill].decode_reserve !== 1'b1 || outputs[fill].can_reserve !== 1'b1) begin
            fail($sformatf("fill %0d: decode_reserve %b, can_reserve %b as the last instruction leaves, expected 1, 1",
                fill, outputs[fill].decode_reserve, outputs[fill].can_reserve));
        end
    end
    idle(1);
    for (int fill = 0; fill < COPIES; fill++) begin
        sent = outputs[fill].group;
        valid_lanes = 0;
        for (int lane = 0; lane < LANES; lane++) begin
            valid_lanes = valid_lanes + (sent[lane].valid === 1'b1 ? 1 : 0);
        end
        if (valid_lanes !== 1 || sent[0].valid !== 1'b1 || sent[0].pc !== 32'h106) begin
            fail($sformatf("fill %0d: %0d instructions left, the first at %h, expected one at 00000106", fill,
                valid_lanes, sent[0].pc));
        end
        if (states[fill].buffer_count !== 0 || states[fill].used !== 1 || states[fill].have_pc !== 1'b1 ||
                states[fill].pc !== 32'h108) begin
            fail($sformatf("fill %0d: %0d lines buffered, %0d slots used, open run %b at %h, expected 0, 1, 1 at 00000108",
                fill, states[fill].buffer_count, states[fill].used, states[fill].have_pc, states[fill].pc));
        end
    end
    idle(30);
endtask

task automatic case_absent();
    int index;
    int mark;

    reset_case("absent");
    compared = 0;
    absent_pops = 0;
    vacant_faults = 0;
    org(32'h100);
    for (int parcel = 0; parcel < FETCH1_LINE_BYTES / 2; parcel++) begin
        put16(rvc_li(8, parcel));
    end
    if (CAPACITY > 1 && LIMIT > 1) begin
        pop_before_absent_line();
    end
    for (int parcel = 0; parcel < FETCH1_LINE_BYTES / 2; parcel++) begin
        decode_mode = 1;
        mark = cycle;
        redirect(BRANCH_INTERRUPT, 32'h100 + 2 * parcel);
        idle(1);
        source_enable = 1'b1;
        idle(1);
        source_enable = 1'b0;
        idle(6);
        decode_mode = 0;
        idle(6);
        expect_out(32'h106, mark, index);
        if (find_out(32'h108, mark) >= 0) begin
            fail("the fixture expects no line behind 0x100");
        end
    end
    decode_mode = 1;
    redirect(BRANCH_INTERRUPT, 32'h7f8);
    idle(1);
    source_enable = 1'b1;
    idle(12);
    redirect(BRANCH_INTERRUPT, 32'h100);
    idle(4);
    decode_mode = 0;
    idle(12);
    for (int parcel = 0; parcel < FETCH1_LINE_BYTES / 2; parcel++) begin
        mark = cycle;
        redirect(BRANCH_INTERRUPT, FAULT_BASE + 2 * parcel);
        idle(16);
        expect_out(FAULT_BASE + 2 * parcel, mark, index);
        if (out_log[index].lane.access_fault !== 1'b1) begin
            fail("the fixture expects a fetch fault");
        end
    end
    if (absent_pops === 0 || (CAPACITY > 1 && vacant_faults === 0)) begin
        fail("the fixture misses a pop beside an absent line or a flush of a faulting one");
    end

    auto_execute = 1'b1;
    interrupt_percent = 10;
    decode_mode = 2;
    decode_percent = 60;
    source_percent = 80;
    source_latency_max = 3;
    random_program();
    trap_entry();
    idle(RANDOM_CYCLES);
    $display("fetch2_tb absent: %0d cycles compared, %0d pops beside an absent line, %0d flushes of a faulting line",
        compared, absent_pops, vacant_faults);
endtask
