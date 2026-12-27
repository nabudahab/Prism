`timescale 1ns/1ps
`include "memory_bus_pkg.vh"
`include "coherence_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"

// tile_fabric_cdc between a scripted tile on tile_clk and a fabric model on
// clk, in independent trials. Each trial runs its case once per clock plan and
// fabric stage combination, resetting both domains between runs.
// Clock plans (tile period : fabric period, fabric period 10 ns): 1:1 with a
// 2.3 ns tile phase offset, 2:1, 1:2, 3:2, 2:3, 5:3 and 3:5. The locks case also tests
// cancellations at 1:20 with a 200 ns fabric period. BYPASS trials wire
// the tile straight to the fabric model on one clock, as cpu.sv does for a
// tile on the fabric clock, and run the same cases as a reference.
// Stage key: bit 0 adds a request-capture edge and bit 1 a response edge to
// every fabric wait, as REGISTERED_REQUEST and REGISTERED_RESPONSE do in
// atomic_snoop_bus.sv; each beat adds zero to three random edges.
// The fabric model holds 256 beats (address bits 10:3), errors every beat and
// fetch at 0xEE??_????, reports shared for lines with address bit 5 set,
// grants locks after lock_needed edges and runs bench-driven peer snoops.
// Fabric-side checks: request fields stay stable until completion except on
// the edge that delivers a snoop answer or through the cycle after
// SNOOP_WRITE_FAILED; a line's low beat comes first and its
// high beat keeps the line and request; a paused write-back reads nothing; a
// lock holds its line. Tile-side checks: no command between the beats of a
// line, on the cycle after a completion, or without a SNOOP_NONE cycle after
// another command; a granted lock is in effect at the fabric; COHERENT=0 ties
// the sideband off. Cases check data, errors, shared, ordering and counts.
// Cases: beats, lines, snoops, locks, reset; +case=<name> selects one.
// Trials: beats COHERENT=0/1 with and without the bridge; lines, snoops and
// locks COHERENT=1 with and without it; reset COHERENT=0/1 through it.
// Case files beside this bench use tile_fabric_cdc_tb_<case>.svh.
// Run: make sim source/soc/component.toml BENCH=tile_fabric_cdc_tb
module tile_fabric_cdc_tb;
    localparam int TRIALS = 12;
    wire [TRIALS-1:0] done;
    tile_fabric_cdc_trial #(.CASE(0), .COHERENT(0), .BYPASS(0)) beats_private(done[0]);
    tile_fabric_cdc_trial #(.CASE(0), .COHERENT(0), .BYPASS(1)) beats_private_bypass(done[1]);
    tile_fabric_cdc_trial #(.CASE(0), .COHERENT(1), .BYPASS(0)) beats_coherent(done[2]);
    tile_fabric_cdc_trial #(.CASE(0), .COHERENT(1), .BYPASS(1)) beats_coherent_bypass(done[3]);
    tile_fabric_cdc_trial #(.CASE(1), .COHERENT(1), .BYPASS(0)) lines(done[4]);
    tile_fabric_cdc_trial #(.CASE(1), .COHERENT(1), .BYPASS(1)) lines_bypass(done[5]);
    tile_fabric_cdc_trial #(.CASE(2), .COHERENT(1), .BYPASS(0)) snoops(done[6]);
    tile_fabric_cdc_trial #(.CASE(2), .COHERENT(1), .BYPASS(1)) snoops_bypass(done[7]);
    tile_fabric_cdc_trial #(.CASE(3), .COHERENT(1), .BYPASS(0)) locks(done[8]);
    tile_fabric_cdc_trial #(.CASE(3), .COHERENT(1), .BYPASS(1)) locks_bypass(done[9]);
    tile_fabric_cdc_trial #(.CASE(4), .COHERENT(0), .BYPASS(0)) reset_private(done[10]);
    tile_fabric_cdc_trial #(.CASE(4), .COHERENT(1), .BYPASS(0)) reset_coherent(done[11]);

    initial begin
        wait (&done);
        $display("PASS tile_fabric_cdc_tb: all %0d trials", TRIALS);
        $finish;
    end
endmodule

// One bridge (or bypass), its clocks, the fabric model and the tile-side
// monitors. CASE: 0 beats, 1 lines, 2 snoops, 3 locks, 4 reset.
// Run: make sim source/soc/component.toml BENCH=tile_fabric_cdc_tb
module tile_fabric_cdc_trial #(
    parameter int CASE = 0,
    parameter bit COHERENT = 1,
    parameter bit BYPASS = 0
) (
    output logic done
);
    import memory_bus_pkg::*;
    import coherence_pkg::*;

    localparam logic [31:0] RAM = 32'h8000_0000;
    localparam logic [31:0] FAULT = 32'hee00_0000; // every beat and fetch here completes with error
    localparam int CLOCK_PLANS = 7;
    localparam int RUNS = BYPASS ? 4 : CLOCK_PLANS * 4;
    localparam int TIMEOUT_EDGES = 400; // longest wait for one completion, grant or answer

    typedef struct packed {
        coherent_request_t request;
        logic read;
        logic write;
        logic [31:0] address;
        beat_t write_data;
        byte_mask_t mask;
    } beat_request_t;

    initial begin
        done = 1'b0;
    end

    function automatic string case_name();
        case (CASE)
            0: begin
                return "beats";
            end

            1: begin
                return "lines";
            end

            2: begin
                return "snoops";
            end

            3: begin
                return "locks";
            end

            default: begin
                return "reset";
            end
        endcase
    endfunction

    // Clocks. tile_half and fabric_half change only while both resets are held.
    real tile_half = 5.0;
    real fabric_half = 5.0;
    logic clk = 1'b0;
    logic own_tile_clk = 1'b0;
    logic tile_clk;
    logic n_rst = 1'b0;
    logic tile_n_rst = 1'b0;
    always begin
        #(fabric_half);
        clk = !clk;
    end
    initial begin
        #2.3;
        forever begin
            #(tile_half);
            own_tile_clk = !own_tile_clk;
        end
    end
    assign tile_clk = BYPASS ? clk : own_tile_clk;

    // tile_in_reset as cpu.sv derives it: set by the tile reset, released on clk.
    (* ASYNC_REG = "TRUE" *) logic [1:0] tile_reset_sync;
    logic tile_in_reset;
    always_ff @(posedge clk or negedge tile_n_rst) begin
        if (!tile_n_rst) begin
            tile_reset_sync <= 2'b11;
        end
        else begin
            tile_reset_sync <= {tile_reset_sync[0], 1'b0};
        end
    end
    assign tile_in_reset = tile_reset_sync[1];

    cache_fabric_if tile_bus();
    coherent_bus_if tile_coherent();
    cache_fabric_if fabric_bus();
    coherent_bus_if fabric_coherent();

    if (BYPASS) begin : same_clock
        assign fabric_bus.instruction_read = tile_bus.instruction_read;
        assign fabric_bus.instruction_address = tile_bus.instruction_address;
        assign tile_bus.instruction_wait = fabric_bus.instruction_wait;
        assign tile_bus.instruction_error = fabric_bus.instruction_error;
        assign tile_bus.instruction_data = fabric_bus.instruction_data;
        assign fabric_bus.data_read = tile_bus.data_read;
        assign fabric_bus.data_write = tile_bus.data_write;
        assign fabric_bus.data_address = tile_bus.data_address;
        assign fabric_bus.data_write_data = tile_bus.data_write_data;
        assign fabric_bus.data_mask = tile_bus.data_mask;
        assign tile_bus.data_wait = fabric_bus.data_wait;
        assign tile_bus.data_error = fabric_bus.data_error;
        assign tile_bus.data_read_data = fabric_bus.data_read_data;
        if (COHERENT) begin : sideband
            assign fabric_coherent.request = tile_coherent.request;
            assign fabric_coherent.snoop_response = tile_coherent.snoop_response;
            assign fabric_coherent.snoop_line = tile_coherent.snoop_line;
            assign fabric_coherent.lock = tile_coherent.lock;
            assign fabric_coherent.lock_address = tile_coherent.lock_address;
            assign tile_coherent.shared = fabric_coherent.shared;
            assign tile_coherent.upgrade_wait = fabric_coherent.upgrade_wait;
            assign tile_coherent.snoop_command = fabric_coherent.snoop_command;
            assign tile_coherent.snoop_address = fabric_coherent.snoop_address;
            assign tile_coherent.lock_wait = fabric_coherent.lock_wait;
        end
        else begin : no_peer
            assign fabric_coherent.request = COHERENT_NONE;
            assign fabric_coherent.snoop_response = SNOOP_MISS;
            assign fabric_coherent.snoop_line = '0;
            assign fabric_coherent.lock = 1'b0;
            assign fabric_coherent.lock_address = '0;
            assign tile_coherent.shared = 1'b0;
            assign tile_coherent.upgrade_wait = 1'b0;
            assign tile_coherent.snoop_command = SNOOP_NONE;
            assign tile_coherent.snoop_address = '0;
            assign tile_coherent.lock_wait = 1'b0;
        end
    end
    else begin : crossing
        tile_fabric_cdc #(.COHERENT(COHERENT)) dut(
            .clk(clk),
            .n_rst(n_rst),
            .tile_in_reset(tile_in_reset),
            .tile_clk(tile_clk),
            .tile_n_rst(tile_n_rst),
            .tile_bus(tile_bus),
            .tile_coherent(tile_coherent),
            .fabric_bus(fabric_bus),
            .fabric_coherent(fabric_coherent)
        );
    end

    string label = "";
    int run_index = 0;

    task automatic check(input bit condition, input string message);
        if (!condition) begin
            $fatal(1, "tile_fabric_cdc case=%s coherent=%0d bypass=%0d %s t=%0t: %s",
                case_name(), COHERENT, BYPASS, label, $time, message);
        end
    endtask

    function automatic logic fault_address(input logic [31:0] address);
        return address[31:24] == FAULT[31:24];
    endfunction

    function automatic beat_t fetch_word(input logic [31:0] address);
        return {~address, address ^ 32'h2468_ace0};
    endfunction

    function automatic logic shared_line(input logic [31:0] address);
        return COHERENT && address[5];
    endfunction

    function automatic beat_t merge(input beat_t old, input beat_t data, input byte_mask_t mask);
        beat_t result;
        for (int lane = 0; lane < BEAT_BYTES; lane++) begin
            result[lane*8 +: 8] = mask[lane] ? data[lane*8 +: 8] : old[lane*8 +: 8];
        end
        return result;
    endfunction

    // Fabric model (clk). Wait and grant state that feeds the bridge changes
    // with nonblocking assignments. storage changes at once on a write
    // completion, whose read data no one samples; counters and flags are
    // bench-side and blocking.
    beat_t storage[256];
    int request_stage = 0;
    int response_stage = 0;
    int max_wait = 3; // random extra edges per beat
    int lock_needed = 2; // edges before a lock takes effect
    bit hold_requests = 1'b0; // withhold every completion and fetch
    bit peer_busy = 1'b0; // a bench peer transaction holds the bus
    int data_age = 0;
    int data_needed = 0;
    int fetch_age = 0;
    int fetch_needed = 0;
    int lock_age = 0;
    logic lock_granted = 1'b0;

    logic fabric_upgrade;
    logic data_present;
    logic data_ready;
    assign fabric_upgrade = COHERENT && fabric_coherent.request == COHERENT_UPGRADE &&
        !fabric_bus.data_read && !fabric_bus.data_write;
    assign data_present = fabric_bus.data_read || fabric_bus.data_write || fabric_upgrade;
    assign data_ready = data_present && !peer_busy && !hold_requests && data_age >= data_needed;
    assign fabric_bus.data_wait = !(data_ready && (fabric_bus.data_read || fabric_bus.data_write));
    assign fabric_bus.data_error = fault_address(fabric_bus.data_address);
    assign fabric_bus.data_read_data = storage[fabric_bus.data_address[10:3]];
    assign fabric_bus.instruction_wait = !(fabric_bus.instruction_read && !hold_requests && fetch_age >= fetch_needed);
    assign fabric_bus.instruction_error = fault_address(fabric_bus.instruction_address);
    assign fabric_bus.instruction_data = fetch_word(fabric_bus.instruction_address);
    assign fabric_coherent.upgrade_wait = !(data_ready && fabric_upgrade);
    assign fabric_coherent.shared = shared_line(fabric_bus.data_address);
    assign fabric_coherent.lock_wait = !(fabric_coherent.lock && lock_granted);

    beat_request_t fabric_current;
    assign fabric_current = '{request: fabric_coherent.request, read: fabric_bus.data_read,
        write: fabric_bus.data_write, address: fabric_bus.data_address,
        write_data: fabric_bus.data_write ? fabric_bus.data_write_data : '0,
        mask: fabric_bus.data_write ? fabric_bus.data_mask : '0};

    // Bench-side fabric observations.
    bit line_open = 1'b0; // between the beats of the presented line
    logic [31:0] line_address = '0;
    coherent_request_t line_request = COHERENT_NONE;
    bit completed_last = 1'b0; // own completion on the latest clk edge
    bit held_valid = 1'b0; // a request waited across the latest clk edge
    beat_request_t held;
    logic [31:0] held_fetch_address = '0;
    bit fetch_waited = 1'b0;
    snoop_response_t previous_response = SNOOP_PENDING;
    logic previous_lookup = 1'b0;
    bit [1:0] failure_recent = '0; // SNOOP_WRITE_FAILED on the latest edge, and on the one before
    logic previous_lock = 1'b0;
    logic [31:0] previous_lock_address = '0;
    int fabric_beats = 0;
    int fabric_upgrades = 0;
    int fabric_fetches = 0;
    int paced_edges = 0;
    int lock_rises = 0;
    int lock_falls = 0;

    always @(posedge clk) begin
        logic beat_done;
        logic upgrade_done;
        logic lookup;
        logic answer_edge;
        logic line_kind;
        if (!n_rst) begin
            // Each run starts from a pattern that differs between runs.
            for (int index = 0; index < 256; index++) begin
                storage[index] = {32'(index) * 32'h0101_0101 ^ 32'(run_index), ~(32'(index) * 32'h0303_0303)};
            end
            data_age <= 0;
            data_needed <= 0;
            fetch_age <= 0;
            fetch_needed <= 0;
            lock_age <= 0;
            lock_granted <= 1'b0;
            line_open = 1'b0;
            completed_last = 1'b0;
            held_valid = 1'b0;
            fetch_waited = 1'b0;
            previous_response = SNOOP_PENDING;
            previous_lookup = 1'b0;
            failure_recent = '0;
            previous_lock = 1'b0;
        end
        else begin
            beat_done = (fabric_bus.data_read || fabric_bus.data_write) && !fabric_bus.data_wait;
            upgrade_done = fabric_upgrade && !fabric_coherent.upgrade_wait;
            lookup = fabric_coherent.snoop_command inside {SNOOP_READ, SNOOP_INVALIDATE};
            answer_edge = COHERENT && previous_lookup && previous_response == SNOOP_PENDING &&
                fabric_coherent.snoop_response != SNOOP_PENDING;
            line_kind = fabric_coherent.request inside {COHERENT_READ, COHERENT_READ_EXCLUSIVE, COHERENT_WRITEBACK};
            if (!COHERENT) begin
                check(fabric_coherent.request == COHERENT_NONE && fabric_coherent.snoop_response == SNOOP_MISS &&
                    !fabric_coherent.lock, "COHERENT=0 drives the fabric sideband");
            end
            if (held_valid && fabric_current != held) begin
                check(answer_edge || failure_recent != '0, $sformatf("request %0d %08x changed to %0d %08x before completion off an answer edge",
                    int'(held.request), held.address, int'(fabric_current.request), fabric_current.address));
            end
            if (fetch_waited) begin
                check(fabric_bus.instruction_read && fabric_bus.instruction_address == held_fetch_address,
                    "fetch changed before completion");
            end
            if (line_open) begin
                check(fabric_coherent.request == line_request && fabric_bus.data_address == (line_address | 32'h8),
                    "line beat changed between beats");
                check(!fabric_bus.data_read || line_request != COHERENT_WRITEBACK, "write-back read between beats");
                check(fabric_coherent.snoop_command == SNOOP_NONE, "snoop inside the requester's line");
                if (line_request == COHERENT_WRITEBACK && !fabric_bus.data_write) begin
                    paced_edges++;
                end
            end
            else if (data_present && line_kind && !fabric_upgrade) begin
                check(!fabric_bus.data_address[3], "line started with its high beat");
            end
            if (beat_done) begin
                fabric_beats++;
                if (fabric_bus.data_write && !fabric_bus.data_error) begin
                    storage[fabric_bus.data_address[10:3]] = merge(storage[fabric_bus.data_address[10:3]],
                        fabric_bus.data_write_data, fabric_bus.data_mask);
                end
                if (line_open) begin
                    line_open = 1'b0;
                end
                else if (line_kind && !fabric_bus.data_error) begin
                    line_open = 1'b1;
                    line_address = fabric_bus.data_address;
                    line_request = fabric_coherent.request;
                end
            end
            if (upgrade_done) begin
                fabric_upgrades++;
            end
            if (fabric_bus.instruction_read && !fabric_bus.instruction_wait) begin
                fabric_fetches++;
            end
            completed_last = beat_done || upgrade_done;
            held_valid = data_present && !beat_done && !upgrade_done;
            held = fabric_current;
            fetch_waited = fabric_bus.instruction_read && fabric_bus.instruction_wait;
            held_fetch_address = fabric_bus.instruction_address;

            // Waits restart for each presentation; a line's high beat is a new one.
            if (!data_present || beat_done || upgrade_done) begin
                data_age <= 0;
                data_needed <= request_stage + response_stage + $urandom_range(max_wait, 0);
            end
            else begin
                data_age <= data_age + 1;
            end
            if (!fabric_bus.instruction_read || !fabric_bus.instruction_wait) begin
                fetch_age <= 0;
                fetch_needed <= request_stage + response_stage + $urandom_range(max_wait, 0);
            end
            else begin
                fetch_age <= fetch_age + 1;
            end

            if (fabric_coherent.lock && !previous_lock) begin
                lock_rises++;
            end
            if (!fabric_coherent.lock && previous_lock) begin
                lock_falls++;
            end
            if (fabric_coherent.lock && previous_lock) begin
                check(fabric_coherent.lock_address[31:4] == previous_lock_address[31:4], "lock changed line while held");
            end
            if (!fabric_coherent.lock) begin
                lock_age <= 0;
                lock_granted <= 1'b0;
            end
            else if (!lock_granted) begin
                lock_age <= lock_age + 1;
                lock_granted <= lock_age >= lock_needed;
            end
            previous_lock = fabric_coherent.lock;
            previous_lock_address = fabric_coherent.lock_address;
            previous_lookup = lookup;
            failure_recent = {failure_recent[0], fabric_coherent.snoop_command == SNOOP_WRITE_FAILED};
            previous_response = fabric_coherent.snoop_response;
        end
    end

    // A peer transaction that snoops this requester. It starts outside the
    // requester's line and not on the edge after its completion, holds the
    // requester's own beats meanwhile, and keeps one SNOOP_NONE cycle around
    // each command. write_failed follows the lookup with SNOOP_WRITE_FAILED.
    task automatic peer_snoop(input snoop_command_t command, input logic [31:0] address, input bit write_failed,
        output snoop_response_t response, output beat_t [LINE_BEATS-1:0] line);
        int edges;
        @(negedge clk);
        while (line_open || completed_last) begin
            @(negedge clk);
        end
        peer_busy = 1'b1;
        fabric_coherent.snoop_command = command;
        fabric_coherent.snoop_address = address;
        edges = 0;
        #0.1;
        while (fabric_coherent.snoop_response == SNOOP_PENDING) begin
            @(negedge clk);
            #0.1;
            edges++;
            check(edges <= TIMEOUT_EDGES, $sformatf("%s of %08x unanswered", command.name(), address));
        end
        response = fabric_coherent.snoop_response;
        line = fabric_coherent.snoop_line;
        @(negedge clk);
        fabric_coherent.snoop_command = SNOOP_NONE;
        fabric_coherent.snoop_address = '0;
        if (write_failed) begin
            @(negedge clk);
            fabric_coherent.snoop_command = SNOOP_WRITE_FAILED;
            fabric_coherent.snoop_address = address;
            @(negedge clk);
            fabric_coherent.snoop_command = SNOOP_NONE;
            fabric_coherent.snoop_address = '0;
        end
        @(negedge clk);
        peer_busy = 1'b0;
    endtask

    // Tile side (tile_clk). Tasks change the tile's outputs on falling edges.
    bit tile_line_open = 1'b0; // the driver is between the beats of a line
    bit responder_auto = 1'b1; // the responder answers lookups; cases may answer instead
    snoop_response_t responder_answer = SNOOP_MISS;
    beat_t [LINE_BEATS-1:0] responder_line = '0;
    int responder_delay = 1; // falling edges after the command before the answer
    int responder_edges = 0;
    bit tile_completed_last = 1'b0;
    snoop_command_t tile_previous_command = SNOOP_NONE;
    logic [31:0] tile_previous_address = '0;
    int tile_beats = 0;
    int tile_lookups = 0;
    int tile_write_failures = 0;
    int beats_at_lookup = 0; // tile_beats when the latest lookup reached the tile
    logic [31:0] lookup_address = '0;

    always @(negedge tile_clk) begin
        if (responder_auto) begin
            if (!tile_n_rst || !(tile_coherent.snoop_command inside {SNOOP_READ, SNOOP_INVALIDATE})) begin
                tile_coherent.snoop_response = SNOOP_PENDING;
                responder_edges = 0;
            end
            else begin
                if (responder_edges >= responder_delay) begin
                    tile_coherent.snoop_response = responder_answer;
                    tile_coherent.snoop_line = responder_line;
                end
                responder_edges++;
            end
        end
    end

    always @(posedge tile_clk) begin
        logic beat_complete;
        logic upgrade_complete;
        snoop_command_t command;
        if (!tile_n_rst) begin
            tile_completed_last = 1'b0;
            tile_previous_command = SNOOP_NONE;
        end
        else begin
            command = tile_coherent.snoop_command;
            beat_complete = (tile_bus.data_read || tile_bus.data_write) && !tile_bus.data_wait;
            upgrade_complete = COHERENT && tile_coherent.request == COHERENT_UPGRADE && !tile_bus.data_read &&
                !tile_bus.data_write && !tile_coherent.upgrade_wait;
            if (!COHERENT) begin
                check(command == SNOOP_NONE && !tile_coherent.shared && !tile_coherent.upgrade_wait &&
                    !tile_coherent.lock_wait, "COHERENT=0 drives the tile sideband");
            end
            if (command != SNOOP_NONE) begin
                check(!tile_line_open, "snoop between the beats of the tile's line");
                check(!tile_completed_last, "snoop on the cycle after a completion");
                if (tile_previous_command != SNOOP_NONE) begin
                    check(tile_previous_command != SNOOP_WRITE_FAILED && command == tile_previous_command &&
                        tile_coherent.snoop_address == tile_previous_address,
                        "commands without a SNOOP_NONE cycle between them");
                end
                else if (command == SNOOP_WRITE_FAILED) begin
                    tile_write_failures++;
                end
                else begin
                    tile_lookups++;
                    beats_at_lookup = tile_beats;
                    lookup_address = tile_coherent.snoop_address;
                end
            end
            if (tile_coherent.lock && !tile_coherent.lock_wait) begin
                check(fabric_coherent.lock && lock_granted &&
                    fabric_coherent.lock_address[31:4] == tile_coherent.lock_address[31:4],
                    "tile sees a grant the fabric has not given");
            end
            if (beat_complete) begin
                tile_beats++;
            end
            tile_completed_last = beat_complete || upgrade_complete;
            tile_previous_command = command;
            tile_previous_address = tile_coherent.snoop_address;
        end
    end

    task automatic clear_tile();
        tile_bus.instruction_read = 1'b0;
        tile_bus.instruction_address = '0;
        tile_bus.data_read = 1'b0;
        tile_bus.data_write = 1'b0;
        tile_bus.data_address = '0;
        tile_bus.data_write_data = '0;
        tile_bus.data_mask = '0;
        tile_coherent.request = COHERENT_NONE;
        tile_coherent.snoop_response = SNOOP_PENDING;
        tile_coherent.snoop_line = '0;
        tile_coherent.lock = 1'b0;
        tile_coherent.lock_address = '0;
        tile_line_open = 1'b0;
        responder_auto = 1'b1;
    endtask

    task automatic hold_resets();
        n_rst = 1'b0;
        tile_n_rst = 1'b0;
        clear_tile();
        fabric_coherent.snoop_command = SNOOP_NONE;
        fabric_coherent.snoop_address = '0;
        peer_busy = 1'b0;
        hold_requests = 1'b0;
    endtask

    // Release the fabric first, then the tile, each on its own falling edge.
    task automatic release_resets();
        repeat (3) begin
            @(negedge clk);
        end
        repeat (3) begin
            @(negedge tile_clk);
        end
        @(negedge clk);
        n_rst = 1'b1;
        @(negedge tile_clk);
        tile_n_rst = 1'b1;
        while (tile_in_reset) begin
            @(negedge clk);
        end
        repeat (2) begin
            @(negedge tile_clk);
        end
    endtask

    // Select run's clock plan and stages and reset both domains; the fabric
    // model refills its memory while n_rst is low.
    task automatic configure(input int run);
        int plan;
        int stages;
        plan = BYPASS ? 0 : run / 4;
        stages = run % 4;
        run_index = run;
        hold_resets();
        case (plan)
            0: begin
                tile_half = 5.0;
                fabric_half = 5.0;
            end

            1: begin
                tile_half = 10.0;
                fabric_half = 5.0;
            end

            2: begin
                tile_half = 5.0;
                fabric_half = 10.0;
            end

            3: begin
                tile_half = 7.5;
                fabric_half = 5.0;
            end

            4: begin
                tile_half = 5.0;
                fabric_half = 7.5;
            end

            5: begin
                tile_half = 25.0 / 3.0;
                fabric_half = 5.0;
            end

            default: begin
                tile_half = 5.0;
                fabric_half = 25.0 / 3.0;
            end
        endcase
        request_stage = stages % 2;
        response_stage = stages / 2;
        max_wait = 3;
        lock_needed = 2;
        responder_answer = SNOOP_MISS;
        responder_line = '0;
        responder_delay = 1;
        label = $sformatf("run=%0d tile_half=%.3f fabric_half=%.3f stages=%0d", run, tile_half, fabric_half, stages);
        release_resets();
    endtask

    // Wait from a falling tile_clk edge for the presented beat (or upgrade)
    // to complete, then return on the falling edge after its completion edge.
    task automatic await_completion(input bit upgrade, input string what, output beat_t data,
        output logic error, output logic shared);
        int edges;
        edges = 0;
        #0.1;
        while (upgrade ? tile_coherent.upgrade_wait : tile_bus.data_wait) begin
            @(negedge tile_clk);
            #0.1;
            edges++;
            check(edges <= TIMEOUT_EDGES, {what, " stalled"});
        end
        data = tile_bus.data_read_data;
        error = tile_bus.data_error;
        shared = tile_coherent.shared;
        @(posedge tile_clk);
        @(negedge tile_clk);
    endtask

    task automatic present(input coherent_request_t request, input logic read, input logic write,
        input logic [31:0] address, input beat_t data, input byte_mask_t mask);
        tile_coherent.request = COHERENT ? request : COHERENT_NONE;
        tile_bus.data_read = read;
        tile_bus.data_write = write;
        tile_bus.data_address = address;
        tile_bus.data_write_data = data;
        tile_bus.data_mask = mask;
    endtask

    task automatic idle_data();
        present(COHERENT_NONE, 1'b0, 1'b0, '0, '0, '0);
    endtask

    // One fetch, checked against the fabric model's word and error.
    task automatic tile_fetch(input logic [31:0] address);
        int edges;
        @(negedge tile_clk);
        tile_bus.instruction_read = 1'b1;
        tile_bus.instruction_address = address;
        edges = 0;
        #0.1;
        while (tile_bus.instruction_wait) begin
            @(negedge tile_clk);
            #0.1;
            edges++;
            check(edges <= TIMEOUT_EDGES, $sformatf("fetch of %08x stalled", address));
        end
        check(tile_bus.instruction_error == fault_address(address) &&
            (fault_address(address) || tile_bus.instruction_data == fetch_word(address)),
            $sformatf("fetch of %08x returned %016x error=%0d", address, tile_bus.instruction_data,
                tile_bus.instruction_error));
        @(posedge tile_clk);
        @(negedge tile_clk);
        tile_bus.instruction_read = 1'b0;
    endtask

    // One nonallocating beat from a falling edge; checks data, error and memory.
    task automatic tile_single(input logic write, input logic [31:0] address, input beat_t data,
        input byte_mask_t mask);
        beat_t expected;
        beat_t result;
        logic error;
        logic shared;
        expected = storage[address[10:3]];
        present(COHERENT_NONE, !write, write, address, data, mask);
        await_completion(1'b0, $sformatf("beat at %08x", address), result, error, shared);
        idle_data();
        check(error == fault_address(address), $sformatf("beat at %08x error=%0d", address, error));
        if (!error && !write) begin
            check(result == expected, $sformatf("read of %08x returned %016x, expected %016x", address, result, expected));
        end
        if (write) begin
            check(storage[address[10:3]] == (error ? expected : merge(expected, data, mask)),
                $sformatf("write of %08x left %016x", address, storage[address[10:3]]));
        end
    endtask

    // A line read (COHERENT_READ or COHERENT_READ_EXCLUSIVE) from a falling
    // edge; a low-beat error ends it. Checks both beats and shared.
    task automatic tile_line_read(input coherent_request_t request, input logic [31:0] line);
        beat_t [LINE_BEATS-1:0] expected;
        beat_t result;
        logic error;
        logic shared;
        expected[0] = storage[line[10:3]];
        expected[1] = storage[line[10:3] | 8'h1];
        present(request, 1'b1, 1'b0, line, '0, '1);
        await_completion(1'b0, $sformatf("%s low beat of %08x", request.name(), line), result, error, shared);
        check(error == fault_address(line), $sformatf("line read of %08x low-beat error=%0d", line, error));
        if (error) begin
            idle_data();
            return;
        end
        check(result == expected[0] && shared == shared_line(line),
            $sformatf("line read of %08x low beat %016x shared=%0d", line, result, shared));
        tile_line_open = 1'b1;
        present(request, 1'b1, 1'b0, line | 32'h8, '0, '1);
        await_completion(1'b0, $sformatf("%s high beat of %08x", request.name(), line), result, error, shared);
        tile_line_open = 1'b0;
        idle_data();
        check(!error && result == expected[1] && shared == shared_line(line),
            $sformatf("line read of %08x high beat %016x shared=%0d", line, result, shared));
    endtask

    // A line write-back from a falling edge. Between its beats the tile holds
    // both enables low for pause edges with a decoy high-beat payload.
    task automatic tile_write_back(input logic [31:0] line, input beat_t [LINE_BEATS-1:0] data, input int pause);
        beat_t result;
        logic error;
        logic shared;
        present(COHERENT_WRITEBACK, 1'b0, 1'b1, line, data[0], '1);
        await_completion(1'b0, $sformatf("write-back low beat of %08x", line), result, error, shared);
        check(!error, $sformatf("write-back of %08x low-beat error", line));
        tile_line_open = 1'b1;
        if (pause > 0) begin
            present(COHERENT_WRITEBACK, 1'b0, 1'b0, line | 32'h8, ~data[1], '1);
            repeat (pause) begin
                @(negedge tile_clk);
            end
        end
        present(COHERENT_WRITEBACK, 1'b0, 1'b1, line | 32'h8, data[1], '1);
        await_completion(1'b0, $sformatf("write-back high beat of %08x", line), result, error, shared);
        tile_line_open = 1'b0;
        idle_data();
        check(!error && storage[line[10:3]] == data[0] && storage[line[10:3] | 8'h1] == data[1],
            $sformatf("write-back of %08x did not reach memory", line));
    endtask

    task automatic tile_upgrade(input logic [31:0] line);
        beat_t result;
        logic error;
        logic shared;
        int upgrades_before;
        upgrades_before = fabric_upgrades;
        present(COHERENT_UPGRADE, 1'b0, 1'b0, line, '0, '0);
        await_completion(1'b1, $sformatf("upgrade of %08x", line), result, error, shared);
        idle_data();
        check(fabric_upgrades == upgrades_before + 1, $sformatf("upgrade of %08x ran %0d fabric upgrades", line,
            fabric_upgrades - upgrades_before));
    endtask

    // Raise lock on address's line from a falling edge and wait for its grant.
    task automatic tile_lock(input logic [31:0] address);
        int edges;
        @(negedge tile_clk);
        tile_coherent.lock = 1'b1;
        tile_coherent.lock_address = address;
        edges = 0;
        #0.1;
        while (tile_coherent.lock_wait) begin
            @(negedge tile_clk);
            #0.1;
            edges++;
            check(edges <= TIMEOUT_EDGES + 4 * lock_needed, $sformatf("lock of %08x not granted", address));
        end
    endtask

    task automatic tile_unlock();
        @(negedge tile_clk);
        tile_coherent.lock = 1'b0;
    endtask

    function automatic logic [31:0] random_beat_address();
        if ($urandom_range(7, 0) == 0) begin
            return FAULT | 32'($urandom_range(255, 0)) << 3;
        end
        return RAM | 32'($urandom_range(255, 0)) << 3;
    endfunction

    function automatic logic [31:0] random_line(input logic shared);
        logic [31:0] line;
        line = RAM | 32'($urandom_range(127, 0)) << 4;
        line[5] = shared;
        return line;
    endfunction

    // A case runs unless +case= names another one.
    function automatic bit selected();
        string name;
        if ($value$plusargs("case=%s", name)) begin
            return name == case_name();
        end
        return 1'b1;
    endfunction

    task automatic finish(input string summary);
        $display("PASS tile_fabric_cdc case=%s coherent=%0d bypass=%0d runs=%0d %s",
            case_name(), COHERENT, BYPASS, RUNS, summary);
        done = 1'b1;
    endtask

    initial begin
        clear_tile();
        fabric_coherent.snoop_command = SNOOP_NONE;
        fabric_coherent.snoop_address = '0;
    end

    if (CASE == 0) begin : beats
        `include "tile_fabric_cdc_tb_beats.svh"
    end
    else if (CASE == 1) begin : lines
        `include "tile_fabric_cdc_tb_lines.svh"
    end
    else if (CASE == 2) begin : snoops
        `include "tile_fabric_cdc_tb_snoops.svh"
    end
    else if (CASE == 3) begin : locks
        `include "tile_fabric_cdc_tb_locks.svh"
    end
    else begin : reset
        `include "tile_fabric_cdc_tb_reset.svh"
    end

    initial begin
        #20ms;
        check(done, "trial timeout");
    end
endmodule
