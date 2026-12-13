`ifndef PRISM_SYSTEM_TB_PERFORMANCE_SVH
`define PRISM_SYSTEM_TB_PERFORMANCE_SVH

package performance_profile_pkg;
    // Earlier blockers take priority in the same-cycle view.
    typedef enum int unsigned {
        retiring, fence, store_queue_wait, mmio, data_access, atomic_execution, multiply, divide,
        recovery, dependency, fetch, sleep, microcode, unknown, cause_count
    } cause_t;

    typedef enum logic [2:0] {ORIGIN_NONE, ORIGIN_IF, ORIGIN_ID, ORIGIN_EX, ORIGIN_MEM} origin_t;
    typedef struct packed {
        cause_t cause;
        origin_t stage;
        int unsigned cycle;
    } bubble_t;
    localparam bubble_t NO_GAP = '{cause: unknown, stage: ORIGIN_NONE, cycle: 0};

    typedef enum int unsigned {
        instruction_beat_wait, data_beat_wait, mmio_beat_wait, line_lock_wait, data_clean_wait, wait_count
    } wait_t;
endpackage

// Passive simulation sampler. Inputs describe the work presented before each
// rising hart clock edge. The enclosing bench requests publication on success.
// HART selects the output files. Hart 0 drives the reference window and
// each peer samples on its own clock while that window is open.
// TRACK_BUBBLES selects the origin tag on empty retirement slots. A core
// that samples retirement at the stall point can set DIRECT_ORIGINS to
// attribute a blocker observed on the sampling edge itself.
module performance_profile #(
    parameter int HART = 0,
    parameter bit APPLICATION = 0,
    parameter bit TRACK_BUBBLES = 0,
    parameter bit DIRECT_ORIGINS = 0
) (
    input logic clk,
    input logic n_rst,
    input performance_profile_pkg::bubble_t bubble,
    input logic retire,
    input logic issue,
    input logic terminal,
    input logic [31:0] retire_pc,
    input logic [31:0] issue_pc,
    input logic [31:0] fetch_pc,
    input logic [performance_profile_pkg::cause_count-1:0] active,
    input logic [performance_profile_pkg::wait_count-1:0] downstream,
    input logic queue_probe,
    input logic queue_enabled,
    input logic finish_requested,
    input logic finish_on_completion,
    input logic reference_window,
    output logic window,
    output bit published
);
    import performance_profile_pkg::*;
    typedef enum {BEFORE_WINDOW, IN_WINDOW, AFTER_WINDOW} window_state_t;
    window_state_t window_state = BEFORE_WINDOW;
    string output_path;
    int trace_file;
    int unsigned trace_limit;
    bit counter_window;
    logic [31:0] start_pc;
    logic [31:0] end_pc;
    logic [31:0] first_pc;
    int cycle_index;
    int first_cycle;
    int cycles;
    int trace_cycles;
    int retirements;
    int overlaps;
    int primary_counts[cause_count];
    int same_cycle_counts[cause_count];
    int active_counts[cause_count];
    int wait_counts[wait_count];

    initial begin
        string trace_path;
        if (!$value$plusargs("PERFORMANCE_JSON=%s", output_path)) begin
            $fatal(1, "PERFORMANCE_PROFILE needs +PERFORMANCE_JSON");
        end
        if (HART != 0) begin
            output_path = $sformatf("%s.hart%0d", output_path, HART);
        end
        counter_window = $test$plusargs("PERFORMANCE_COUNTER");
        if (!APPLICATION) begin
            if (counter_window) begin
                if (!$value$plusargs("REGION_START=%h", start_pc) || !$value$plusargs("REGION_END=%h", end_pc)) begin
                    $fatal(1, "Counter profiling requires REGION_START and REGION_END");
                end
            end
            else if (!$value$plusargs("MEASURE_START=%h", start_pc) || !$value$plusargs("MEASURE_END=%h", end_pc)) begin
                $fatal(1, "Profiling requires MEASURE_START and MEASURE_END");
            end
            if (start_pc == end_pc) begin
                $fatal(1, "Profile boundaries must be different PCs");
            end
        end
        if ($value$plusargs("PERFORMANCE_TRACE=%s", trace_path)) begin
            if (!$value$plusargs("PERFORMANCE_TRACE_LIMIT=%d", trace_limit) || trace_limit == 0) begin
                $fatal(1, "A performance trace requires a positive cycle limit");
            end
            if (HART != 0) begin
                trace_path = $sformatf("%s.hart%0d", trace_path, HART);
            end
            trace_file = $fopen(trace_path, "w");
            if (!trace_file) begin
                $fatal(1, "Cannot open performance trace %s", trace_path);
            end
            $fdisplay(trace_file, "cycle,fetch_pc,retire_pc,primary,active,downstream,same_cycle,origin_stage,origin_cycle");
        end
    end

    task automatic sample();
        cause_t primary;
        cause_t same_cycle;
        string active_names;
        string wait_names;
        same_cycle = unknown;
        if (retire) begin
            same_cycle = retiring;
        end
        else begin
            for (int i = int'(fence); i < int'(unknown); i++) begin
                if (active[i]) begin
                    same_cycle = cause_t'(i);
                    break;
                end
            end
        end
        primary = TRACK_BUBBLES && !retire ? bubble.cause : same_cycle;
        if (TRACK_BUBBLES && bubble.stage != ORIGIN_NONE) begin
            assert (!retire && bubble.cause != retiring && bubble.cycle > 0 &&
                (bubble.cycle < cycle_index ||
                 (DIRECT_ORIGINS && bubble.cycle == cycle_index && active[bubble.cause])))
            else begin
                $fatal(1, "Invalid bubble at cycle %0d from %s cycle %0d", cycle_index, bubble.stage.name(), bubble.cycle);
            end
        end
        cycles++;
        same_cycle_counts[same_cycle]++;
        primary_counts[primary]++;
        if ($countones(active) > 1) begin
            overlaps++;
        end
        for (int i = int'(fence); i < int'(unknown); i++) begin
            if (active[i]) begin
                active_counts[i]++;
                if (trace_file && trace_cycles < trace_limit) begin
                    cause_t cause;
                    cause = cause_t'(i);
                    active_names = {active_names, active_names.len() != 0 ? "|" : "", cause.name()};
                end
            end
        end
        for (int i = 0; i < int'(wait_count); i++) begin
            if (downstream[i]) begin
                wait_counts[i]++;
                if (trace_file && trace_cycles < trace_limit) begin
                    wait_t reason;
                    reason = wait_t'(i);
                    wait_names = {wait_names, wait_names.len() != 0 ? "|" : "", reason.name()};
                end
            end
        end
        if (trace_file && trace_cycles < trace_limit) begin
            bit tagged_slot;
            tagged_slot = TRACK_BUBBLES && bubble.stage != ORIGIN_NONE;
            $fdisplay(trace_file, "%0d,%08x,%s,%s,%s,%s,%s,%s,%s", cycle_index, fetch_pc,
                retire ? $sformatf("%08x", retire_pc) : "", primary.name(), active_names, wait_names,
                same_cycle.name(), tagged_slot ? bubble.stage.name() : "",
                tagged_slot ? $sformatf("%0d", bubble.cycle) : "");
            trace_cycles++;
        end
    endtask

    // Hart 0 defines one interval for the SoC. All samplers observe the
    // pre-edge window, including the closing edge. A counter snapshot
    // measures the edges after the opening snapshot through the closing one.
    if (HART == 0) begin : markers
        logic opening;
        logic closing;
        always_comb begin
            if (APPLICATION) begin
                opening = retire && memory_map_pkg::is_reservable(retire_pc);
                closing = terminal;
            end
            else if (counter_window) begin
                opening = issue && issue_pc == start_pc;
                closing = issue && issue_pc == end_pc;
            end
            else begin
                opening = retire && retire_pc == start_pc;
                closing = retire && retire_pc == end_pc;
            end
            window = window_state == IN_WINDOW ||
                (window_state == BEFORE_WINDOW && opening && !counter_window);
        end

        always @(posedge clk) begin
            if (n_rst) begin
                if (window && closing) begin
                    window_state <= AFTER_WINDOW;
                end
                else if (window_state == BEFORE_WINDOW && opening) begin
                    window_state <= IN_WINDOW;
                end
                if (window_state == BEFORE_WINDOW && opening) begin
                    first_pc <= counter_window ? issue_pc : retire_pc;
                end
            end
        end
    end
    else begin : peer
        assign window = reference_window;
        always @(posedge clk) begin
            if (n_rst && window && window_state == BEFORE_WINDOW) begin
                first_pc <= fetch_pc;
                window_state <= IN_WINDOW;
            end
        end
    end

    always @(posedge clk) begin
        if (n_rst) begin
            cycle_index++;
            if (window) begin
                if (cycles == 0) begin
                    first_cycle = cycle_index;
                end
                if (retire) begin
                    retirements++;
                end
                sample();
            end
        end
    end

    task automatic write_counts(input int stream, input string field, input int counts[cause_count]);
        $fwrite(stream, "\"%s\":{", field);
        for (int i = 0; i < int'(cause_count); i++) begin
            cause_t cause;
            cause = cause_t'(i);
            $fwrite(stream, "%s\"%s\":%0d", i == 0 ? "" : ",", cause.name(), counts[i]);
        end
        $fdisplay(stream, "},");
    endtask

    task automatic finish(input bit finish_on_completion);
        int stream;
        int primary_total;
        int same_cycle_total;
        if (cycles == 0 || (HART == 0 && window_state != AFTER_WINDOW && !finish_on_completion)) begin
            $fatal(1, "Performance measurement window did not complete");
        end
        primary_total = 0;
        same_cycle_total = 0;
        for (int i = 0; i < int'(cause_count); i++) begin
            primary_total += primary_counts[i];
            same_cycle_total += same_cycle_counts[i];
            if (i > int'(retiring) && i < int'(unknown) && same_cycle_counts[i] > active_counts[i]) begin
                $fatal(1, "Hart %0d attributed an inactive cause %0d", HART, i);
            end
        end
        if (primary_total != cycles || same_cycle_total != cycles ||
            primary_counts[retiring] != retirements || same_cycle_counts[retiring] != retirements) begin
            $fatal(1, "Hart %0d profile accounting disagrees over %0d cycles", HART, cycles);
        end
        if (trace_file && trace_cycles != (cycles < trace_limit ? cycles : trace_limit)) begin
            $fatal(1, "Hart %0d trace does not cover the requested prefix", HART);
        end
        if (trace_file) begin
            $fclose(trace_file);
        end
        stream = $fopen(output_path, "w");
        if (!stream) begin
            $fatal(1, "Cannot open performance summary %s", output_path);
        end
        $fdisplay(stream, "{\"cycles\":%0d,\"first_cycle\":%0d,\"last_cycle\":%0d,\"start_pc\":\"0x%08x\",\"trace_cycles\":%0d,\"overlap_cycles\":%0d,\"queue_probe\":%0d,\"queue_enabled\":%0d,",
            cycles, first_cycle, first_cycle + cycles - 1, first_pc, trace_cycles, overlaps, queue_probe, queue_enabled);
        $fdisplay(stream, "\"tracks_bubbles\":%0d,", TRACK_BUBBLES);
        write_counts(stream, "primary", primary_counts);
        write_counts(stream, "same_cycle", same_cycle_counts);
        $fwrite(stream, "\"active\":{");
        for (int i = int'(fence); i < int'(unknown); i++) begin
            cause_t cause;
            cause = cause_t'(i);
            $fwrite(stream, "%s\"%s\":%0d", i == int'(fence) ? "" : ",", cause.name(), active_counts[i]);
        end
        $fdisplay(stream, "},");
        $fwrite(stream, "\"downstream\":{");
        for (int i = 0; i < int'(wait_count); i++) begin
            wait_t reason;
            reason = wait_t'(i);
            $fwrite(stream, "%s\"%s\":%0d", i == 0 ? "" : ",", reason.name(), wait_counts[i]);
        end
        $fdisplay(stream, "}}");
        $fclose(stream);
    endtask

    always @(posedge finish_requested) begin
        finish(finish_on_completion);
        published = 1'b1;
    end
endmodule

`endif
