`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// operand_queue in eleven trials (payload 16 bits), one DUT each, against an
// in-order queue model: a waiting operand captures the value of its unit's
// bus in the first cycle after its push in which that bus carries its tag,
// readiness counts captured operands and, with BYPASS, a head operand whose
// tag bypass carries this cycle (bypass is never captured), operand 0
// includes the push's offset with ADD_OFFSET, pop removes the head, push
// appends behind the entries that remain, flush empties the queue including a
// same-cycle push. Trial key (DEPTH, BYPASS, ADD_OFFSET): (1,0,0), (3,0,0),
// (9,0,0), (1,1,0), (3,1,0), (1,0,1), (3,0,1). Trials 7 and 8 repeat
// (1,0,1) and (3,0,1) with staged buses. A matching result can supply the
// address in its arrival cycle even if the head pops then. Trial 9 is (4,0,0)
// with staged buses and OVERTAKE: while no bus offers a waiting head operand,
// the head outputs show the oldest younger entry with both operands captured
// that has not popped; a pop of it leaves its place until the head leaves, and
// a pop of the head also frees the popped entries directly behind it.
// Trial 10 is the integer unit's queue, (3,1,0) with staged buses, OVERTAKE and
// SPLIT_BYPASS. Tags 2 and 3 belong to loads. Each cycle one load can be owed
// and the other on the cache port; bypass carries the port's load when it hits,
// else the owed one. The head takes either, and a load on the port that misses
// still keeps the head from being overtaken. Half its operands are drawn as
// loads, beside the uniform draw.
// Stimulus, drawn on the falling edge: every bus and bypass valid with
// probability 1/2, all tags from 0-3, so buses other than the operand's often
// carry its tag; pushes with half the operands waiting, one waiting operand
// in 32 on a unit without a bus, which holds the queue until a flush; pops of
// a ready head with probability 1/2, flush once in 64 cycles. push, flush and
// the operands are drawn independently, and a full queue takes a push in the
// cycle of a pop. Every cycle the bench compares head_valid, head_ready and,
// when they are meaningful, head_payload and head_values with the model.
// Each trial must pop at least 1000 entries, half of them with an operand
// captured from a bus, 100 in the cycle of a push into a full queue, meet 100
// waiting operands whose tag only another unit's bus carries and 20 flushes
// with a push, with BYPASS pop 100 that were ready only through bypass, with
// OVERTAKE pop 100 overtakers, and with SPLIT_BYPASS pop 100 that took an owed
// load while bypass carried another.
// Run: make sim source/core_tiles/minor/core.toml BENCH=operand_queue_tb
module operand_queue_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int TRIALS = 11;
    localparam int DEPTHS [TRIALS] = '{1, 3, 9, 1, 3, 1, 3, 1, 3, 4, 3};
    localparam bit BYPASSES [TRIALS] = '{1'b0, 1'b0, 1'b0, 1'b1, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1};
    localparam bit OFFSETS [TRIALS] = '{1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 1'b1, 1'b1, 1'b1, 1'b0, 1'b0};
    localparam bit OVERTAKES [TRIALS] = '{1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 1'b1};
    localparam int SPLIT_TRIAL = 10;
    localparam int MEMORY_UNIT = BUS_COUNT - 1;
    localparam int CYCLES = 20000;

    typedef logic [15:0] payload_t;

    typedef struct packed {
        payload_t payload;
        operand_t [1:0] operands;
        word_t offset; // still to be added to operand 0 when it is captured
        logic waited; // an operand was captured from a bus
        logic spent; // popped as an overtaker, still holding its place
    } entry_t;

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    int cycle = 0;
    int errors = 0;
    int pops [TRIALS];
    int captured_pops [TRIALS];
    int bypass_pops [TRIALS]; // the head was ready only through bypass
    int full_replacements [TRIALS]; // a push took the place a pop freed in a full queue
    int decoys [TRIALS]; // another unit's bus carried a waiting operand's tag
    int flushed_pushes [TRIALS];
    int overtaker_pops [TRIALS];
    int owed_pops [TRIALS]; // an operand came from an owed load while bypass carried another

    always #5 clk = !clk;

    always @(posedge clk) begin
        cycle <= cycle + 1;
    end

    function automatic result_t random_result();
        result_t drawn;
        drawn.valid = $urandom_range(1) == 0;
        drawn.tag = tag_t'($urandom_range(3));
        drawn.value = $urandom();
        return drawn;
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int DEPTH = DEPTHS[trial];
        localparam bit BYPASS = BYPASSES[trial];
        localparam bit ADD_OFFSET = OFFSETS[trial];
        localparam bit STAGED = trial >= 7;
        localparam bit OVERTAKE = OVERTAKES[trial];
        localparam bit SPLIT = trial == SPLIT_TRIAL;

        logic flush = 1'b0;
        logic push = 1'b0;
        payload_t push_payload = '0;
        operand_t [1:0] push_operands = '0;
        word_t push_offset = '0;
        result_t [BUS_COUNT-1:0] buses = '0;
        result_t bypass = '0;
        result_t owed = '0;
        result_t cache = '0; // valid when the port's load hits
        logic cache_live = 1'b0; // a load is on the port
        logic pop = 1'b0;
        logic head_valid;
        logic head_ready;
        payload_t head_payload;
        word_t [1:0] head_values;

        operand_queue #(
            .DEPTH(DEPTH),
            .payload_t(payload_t),
            .BYPASS(BYPASS),
            .ADD_OFFSET(ADD_OFFSET),
            .STAGED_BUSES(STAGED),
            .SPLIT_BYPASS(SPLIT),
            .OVERTAKE(OVERTAKE)
        ) dut (
            .clk(clk),
            .n_rst(n_rst),
            .flush(flush),
            .push(push),
            .push_payload(push_payload),
            .push_operands(push_operands),
            .push_offset(push_offset),
            .buses(buses),
            .bypass(bypass),
            .bypass_cache_valid(cache.valid),
            .bypass_cache_live(cache_live),
            .bypass_cache_tag(cache.tag),
            .bypass_cache_value(cache.value),
            .bypass_owed_value(owed.value),
            .bypass_owed_valid(owed.valid),
            .bypass_owed_tag(owed.tag),
            .pop(pop),
            .head_valid(head_valid),
            .head_ready(head_ready),
            .head_payload(head_payload),
            .head_values(head_values),
            .head_non_cache_values(),
            .head_use_cache_bypass()
        );

        entry_t model [$];

        // A staged result is visible before the model updates its stored entry.
        function automatic operand_t [1:0] model_view(input result_t bypass_bus);
            operand_t [1:0] view;
            view = model.size() != 0 ? model[0].operands : '0;
            for (int source = 0; source < 2; source++) begin
                if (STAGED && model.size() != 0 && !view[source].ready) begin
                    for (int bus = 0; bus < BUS_COUNT; bus++) begin
                        if (bus == int'(view[source].unit) && buses[bus].valid && buses[bus].tag == view[source].tag) begin
                            view[source].ready = 1'b1;
                            view[source].value = buses[bus].value;
                            if (source == 0 && ADD_OFFSET) begin
                                view[source].value += model[0].offset;
                            end
                        end
                    end
                end
                if (BYPASS && !view[source].ready && bypass_bus.valid && bypass_bus.tag == view[source].tag) begin
                    view[source].ready = 1'b1;
                    view[source].value = bypass_bus.value;
                end
                if (SPLIT && !view[source].ready && owed.valid && owed.tag == view[source].tag) begin
                    view[source].ready = 1'b1;
                    view[source].value = owed.value;
                end
            end
            return view;
        endfunction

        function automatic logic model_ready(input result_t bypass_bus);
            operand_t [1:0] view;
            view = model_view(bypass_bus);
            return model.size() != 0 && view[0].ready && view[1].ready;
        endfunction

        // The entry the head outputs show in place of a waiting head, or -1.
        function automatic int model_overtaker(input result_t bypass_bus);
            operand_t [1:0] view;
            if (!OVERTAKE || model.size() == 0 || model_ready(bypass_bus)) begin
                return -1;
            end
            view = model_view(bypass_bus);
            for (int source = 0; source < 2; source++) begin
                if (SPLIT && cache_live && cache.tag == view[source].tag) begin
                    view[source].ready = 1'b1;
                end
            end
            if (view[0].ready && view[1].ready) begin
                return -1;
            end
            for (int entry = 1; entry < model.size(); entry++) begin
                if (!model[entry].spent && model[entry].operands[0].ready && model[entry].operands[1].ready) begin
                    return entry;
                end
            end
            return -1;
        endfunction

        // Entries a pop removes: none for an overtaker, otherwise the head and
        // the spent entries directly behind it.
        function automatic int model_leaving(input result_t bypass_bus);
            int leaving;
            if (model_overtaker(bypass_bus) >= 0) begin
                return 0;
            end
            leaving = 1;
            while (leaving < model.size() && model[leaving].spent) begin
                leaving++;
            end
            return leaving;
        endfunction

        always @(negedge clk) begin
            logic popping;
            result_t next_bypass;
            next_bypass = random_result();
            if (SPLIT) begin
                owed = random_result();
                owed.tag = tag_t'(2 + $urandom_range(1));
                cache = random_result();
                cache.tag = owed.tag ^ tag_t'(1);
                cache_live = cache.valid || $urandom_range(1) == 0;
                next_bypass = cache.valid ? cache : owed;
            end
            bypass <= next_bypass;
            // Draw this cycle's result buses before choosing a legal pop.
            for (int bus = 0; bus < BUS_COUNT; bus++) begin
                buses[bus] = random_result();
            end
            popping = n_rst && (model_ready(next_bypass) || model_overtaker(next_bypass) >= 0) &&
                $urandom_range(1) == 0;
            pop <= popping;
            flush <= n_rst && $urandom_range(63) == 0;
            push <= n_rst && model.size() - (popping ? model_leaving(next_bypass) : 0) < DEPTH &&
                $urandom_range(2) != 0;
            push_payload <= payload_t'($urandom());
            push_offset <= $urandom();
            for (int source = 0; source < 2; source++) begin
                fu_index_t unit;
                unit = fu_index_t'($urandom_range(31) == 0 ? FU_MISC_INDEX : $urandom_range(BUS_COUNT - 1));
                if (SPLIT && $urandom_range(1) == 0) begin
                    unit = fu_index_t'(MEMORY_UNIT);
                end
                push_operands[source].ready <= 1'($urandom_range(1));
                push_operands[source].tag <= !SPLIT ? tag_t'($urandom_range(3)) :
                    tag_t'((int'(unit) == MEMORY_UNIT ? 2 : 0) + $urandom_range(1));
                push_operands[source].unit <= unit;
                push_operands[source].value <= $urandom();
            end
        end

        always @(posedge clk) begin
            if (!n_rst) begin
                model.delete();
                pops[trial] = 0;
                captured_pops[trial] = 0;
                bypass_pops[trial] = 0;
                full_replacements[trial] = 0;
                decoys[trial] = 0;
                flushed_pushes[trial] = 0;
                overtaker_pops[trial] = 0;
                owed_pops[trial] = 0;
            end
            else begin
                logic expected_ready;
                operand_t [1:0] view;
                int shown;
                int leaving;
                shown = model_overtaker(bypass);
                leaving = model_leaving(bypass);
                expected_ready = model_ready(bypass) || shown >= 0;
                view = shown >= 0 ? model[shown].operands : model_view(bypass);
                if (shown < 0) begin
                    shown = 0;
                end
                if (head_valid !== (model.size() != 0) || head_ready !== expected_ready ||
                        (head_valid && head_payload !== model[shown].payload) ||
                        (expected_ready && (head_values[0] !== view[0].value || head_values[1] !== view[1].value))) begin
                    $error("operand_queue_tb: trial %0d cycle %0d: head valid %0d/%0d ready %0d/%0d payload %h/%h values %h/%h %h/%h",
                        trial, cycle, head_valid, model.size() != 0, head_ready, expected_ready, head_payload,
                        model.size() != 0 ? model[shown].payload : '0, head_values[0], view[0].value, head_values[1],
                        view[1].value);
                    errors++;
                end
                if (push && pop && !flush && model.size() == DEPTH) begin
                    full_replacements[trial]++;
                end
                if (push && flush) begin
                    flushed_pushes[trial]++;
                end
                if (SPLIT && pop && !flush && leaving != 0 && owed.valid && cache.valid) begin
                    for (int source = 0; source < 2; source++) begin
                        if (!model[0].operands[source].ready && model[0].operands[source].tag == owed.tag &&
                                !(buses[MEMORY_UNIT].valid && buses[MEMORY_UNIT].tag == owed.tag)) begin
                            owed_pops[trial]++;
                        end
                    end
                end
                for (int entry = 0; entry < model.size(); entry++) begin
                    entry_t waiting;
                    waiting = model[entry];
                    for (int source = 0; source < 2; source++) begin
                        logic own;
                        logic other;
                        own = 1'b0;
                        other = 1'b0;
                        for (int bus = 0; bus < BUS_COUNT; bus++) begin
                            if (!waiting.operands[source].ready && buses[bus].valid &&
                                    buses[bus].tag == waiting.operands[source].tag) begin
                                if (bus == int'(waiting.operands[source].unit)) begin
                                    own = 1'b1;
                                end
                                else begin
                                    other = 1'b1;
                                end
                            end
                        end
                        if (own) begin
                            waiting.operands[source].ready = 1'b1;
                            waiting.operands[source].value = buses[waiting.operands[source].unit].value;
                            if (ADD_OFFSET && source == 0) begin
                                waiting.operands[source].value += waiting.offset;
                            end
                            waiting.waited = 1'b1;
                        end
                        else if (other) begin
                            decoys[trial]++;
                        end
                    end
                    model[entry] = waiting;
                end
                if (flush) begin
                    model.delete();
                end
                else begin
                    if (pop && model.size() != 0) begin
                        pops[trial]++;
                        if (model[shown].waited) begin
                            captured_pops[trial]++;
                        end
                        if (!(model[shown].operands[0].ready && model[shown].operands[1].ready)) begin
                            bypass_pops[trial]++;
                        end
                        if (leaving == 0) begin
                            overtaker_pops[trial]++;
                            model[shown].spent = 1'b1;
                        end
                        for (int gone = 0; gone < leaving; gone++) begin
                            void'(model.pop_front());
                        end
                    end
                    if (push) begin
                        entry_t pushed;
                        pushed.payload = push_payload;
                        pushed.operands = push_operands;
                        if (ADD_OFFSET && push_operands[0].ready) begin
                            pushed.operands[0].value += push_offset;
                        end
                        pushed.offset = push_offset;
                        pushed.waited = 1'b0;
                        pushed.spent = 1'b0;
                        model.push_back(pushed);
                    end
                end
            end
        end
    end

    initial begin
        repeat (3) @(posedge clk);
        #1;
        n_rst = 1'b1;
        repeat (CYCLES) @(posedge clk);
        for (int trial = 0; trial < TRIALS; trial++) begin
            $display("operand_queue_tb: trial %0d: %0d pops, %0d with a captured operand, %0d through bypass, %0d replaced in a full queue, %0d decoys, %0d pushes flushed, %0d overtakers, %0d owed operands",
                trial, pops[trial], captured_pops[trial], bypass_pops[trial], full_replacements[trial], decoys[trial],
                flushed_pushes[trial], overtaker_pops[trial], owed_pops[trial]);
            if (pops[trial] < 1000 || 2 * captured_pops[trial] < pops[trial] || full_replacements[trial] < 100 ||
                    decoys[trial] < 100 || flushed_pushes[trial] < 20 ||
                    (BYPASSES[trial] && bypass_pops[trial] < 100) ||
                    (OVERTAKES[trial] && overtaker_pops[trial] < 100) ||
                    (trial == SPLIT_TRIAL && owed_pops[trial] < 100)) begin
                $error("operand_queue_tb: trial %0d lacks coverage", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "operand_queue_tb: %0d errors", errors);
        end
        $display("operand_queue_tb: PASS");
        $finish;
    end
endmodule
