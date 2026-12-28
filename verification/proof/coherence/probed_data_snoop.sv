`include "dcache_if.vh"
`include "dcache_uarch_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_map_pkg.vh"

// One real cache, an in-order hart driver and a serial, successful fabric.
// The peer issues nonallocating reads and word writes within installed RAM.
// The reference tracks accepted stores, their publication and the backing RAM.
// Run: make prove source/caches/probed_data/component.toml CASE=bmc
module probed_data_snoop #(
    parameter int DATA_BITS = 2, // Symbolic low bits per initial or written word.
    parameter bit TWO_SETS = 0 // Two conflicting lines, plus two more if set.
) (
    input logic clk,
    input coherence_fixture_pkg::hart_choice_t hart_choice,
    input logic [DATA_BITS-1:0] hart_store_data,
    input logic choose_peer,
    input logic choose_peer_write,
    input coherence_fixture_pkg::line_id_t peer_line_choice,
    input coherence_fixture_pkg::word_index_t peer_word_choice,
    input logic [DATA_BITS-1:0] peer_data_choice,
    input logic advance,
    input logic hold_answer,
    input logic [(TWO_SETS ? 4 : 2)-1:0][coherence_fixture_pkg::WORDS-1:0][DATA_BITS-1:0] reset_words
);
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import memory_bus_pkg::*;
    import coherence_fixture_pkg::*;
    import coherence_pkg::*;
    import dcache_uarch_pkg::*;

    localparam int NUM_LINES = TWO_SETS ? 4 : 2;
    // Command capture, lookup, one probe using a read-port slot, then
    // the line beats and the final read-port return.
    localparam int ANSWER_BOUND = LINE_BEATS + 3;
    typedef logic [$clog2(NUM_LINES)-1:0] ram_index_t;

    logic n_rst = 0;
    always_ff @(posedge clk) begin
        n_rst <= 1;
    end

    dcache_if hart();
    coherent_bus_if coherence();
    cache_fabric_if bus();
    dcache dut (
        .clk(clk), .n_rst(n_rst), .dcache(hart), .cache_bus(bus), .coherence(coherence)
    );

    function automatic line_t put_word(input line_t line, input word_index_t offset, input word_t value);
        line_t updated = line;
        updated[32 * offset +: 32] = value;
        return updated;
    endfunction

    function automatic bit modeled_address(input word_t address);
        return (address & ~word_t'(LINE_BYTES - 1)) == address_of(line_of(address)) &&
            (TWO_SETS || ram_index_t'(line_of(address)) == line_of(address));
    endfunction

    coherence_hart #(.DATA_BITS(DATA_BITS), .TWO_SETS(TWO_SETS)) hart_driver (
        .clk(clk), .n_rst(n_rst), .choice(hart_choice),
        .store_data(hart_store_data), .hart(hart)
    );

    // A peer competes for idle arbitration, including before the cache's first
    // refill beat. After completion starts, the fabric serves the full line.
    // The peer holds its command through the answer, then leaves an idle edge.
    typedef enum logic [1:0] {FABRIC_IDLE, FABRIC_LINE, FABRIC_PEER, FABRIC_GAP} fabric_state_t;
    fabric_state_t fabric_state;
    line_id_t next_peer_line;
    line_id_t peer_line;
    word_index_t peer_word;
    word_t peer_data;
    logic peer_write;
    logic lock_held;
    logic start_peer;
    logic complete_peer;
    logic answer_ready;
    logic answer_held;
    snoop_response_t first_answer;
    line_t first_supply;
    logic complete_beat;
    logic grant_upgrade;
    line_id_t bus_line;
    line_beat_t bus_beat;
    line_beat_t expected_beat;
    line_id_t inflight_line;
    coherent_request_t inflight_request;
    logic final_beat;
    logic can_complete_local;

    assign next_peer_line = {TWO_SETS && peer_line_choice[1], peer_line_choice[0]};
    assign start_peer = fabric_state == FABRIC_IDLE && choose_peer &&
        !(coherence.lock && line_of(coherence.lock_address) == next_peer_line);
    assign answer_ready = fabric_state == FABRIC_PEER && coherence.snoop_response != SNOOP_PENDING;
    assign complete_peer = (answer_ready && !hold_answer) || answer_held;
    assign can_complete_local = n_rst && advance &&
        (fabric_state == FABRIC_LINE || (fabric_state == FABRIC_IDLE && !start_peer));
    assign bus_line = line_of(bus.data_address);
    assign bus_beat = line_beat(bus.data_address);
    assign final_beat = bus_beat == line_beat_t'(LINE_BEATS - 1);
    assign complete_beat = can_complete_local && (bus.data_read || bus.data_write);
    assign grant_upgrade = can_complete_local && coherence.request == COHERENT_UPGRADE;
    assign bus.data_wait = !complete_beat;
    assign bus.data_error = 0;
    assign bus.instruction_read = 0;
    assign bus.instruction_address = '0;
    assign bus.instruction_wait = 1;
    assign bus.instruction_error = 0;
    assign bus.instruction_data = '0;
    // This peer never allocates. It releases the line through its one beat.
    assign coherence.shared = 0;
    assign coherence.upgrade_wait = !grant_upgrade;
    assign coherence.lock_wait = !lock_held;
    assign coherence.snoop_command = fabric_state != FABRIC_PEER ? SNOOP_NONE :
        (peer_write ? SNOOP_INVALIDATE : SNOOP_READ);
    assign coherence.snoop_address = address_of(peer_line);

    always_ff @(posedge clk) begin
        if (!n_rst) begin
            fabric_state <= FABRIC_IDLE;
            lock_held <= 0;
            answer_held <= 0;
            expected_beat <= '0;
        end
        else begin
            lock_held <= coherence.lock && (lock_held || fabric_state == FABRIC_IDLE);
            answer_held <= answer_ready && !answer_held && hold_answer;
            if (answer_ready && !answer_held) begin
                first_answer <= coherence.snoop_response;
                first_supply <= coherence.snoop_line;
            end
            case (fabric_state)
                FABRIC_IDLE: begin
                    if (start_peer) begin
                        fabric_state <= FABRIC_PEER;
                        peer_line <= next_peer_line;
                        peer_word <= peer_word_choice;
                        peer_write <= choose_peer_write;
                        peer_data <= word_t'(peer_data_choice);
                    end
                    else if (grant_upgrade || (complete_beat && final_beat)) begin
                        fabric_state <= FABRIC_GAP;
                    end
                    else if (complete_beat) begin
                        fabric_state <= FABRIC_LINE;
                        inflight_line <= bus_line;
                        inflight_request <= coherence.request;
                    end
                end

                FABRIC_LINE: begin
                    if (complete_beat && final_beat) begin
                        fabric_state <= FABRIC_GAP;
                    end
                end

                FABRIC_PEER: begin
                    if (complete_peer) begin
                        fabric_state <= FABRIC_GAP;
                    end
                end

                FABRIC_GAP: begin
                    fabric_state <= FABRIC_IDLE;
                end

                default: begin
                end
            endcase
            if (complete_beat) begin
                expected_beat <= final_beat ? '0 : expected_beat + 1'b1;
            end
        end
    end

    // Publication uses the queue boundary as a timing observation. Address and
    // payload come from the hart's completion, never from the queue or banks.
    logic pending;
    word_t pending_address;
    word_t pending_data;
    logic accepted_store;
    logic queued_store;
    logic published;
    word_t publish_address;
    word_t publish_data;
    assign accepted_store = hart.write_enable && hart.hit;
    assign queued_store = accepted_store && dut.queue_push;
    assign published = (accepted_store && !queued_store) || dut.queue_pop;
    assign publish_address = dut.queue_pop ? pending_address : hart.address;
    assign publish_data = dut.queue_pop ? pending_data : hart.write_data;

    always_ff @(posedge clk) begin
        if (!n_rst) begin
            pending <= 0;
        end
        else begin
            if (queued_store) begin
                pending <= 1;
                pending_address <= hart.address;
                pending_data <= hart.write_data;
            end
            if (dut.queue_pop) begin
                pending <= 0;
            end
        end
    end

    line_t [NUM_LINES-1:0] ram;
    line_t [NUM_LINES-1:0] visible;
    ram_index_t bus_index;
    ram_index_t peer_index;
    line_t peer_source;
    assign bus_index = ram_index_t'(bus_line);
    assign peer_index = ram_index_t'(peer_line);
    assign bus.data_read_data = ram[bus_index][BEAT_W * bus_beat +: BEAT_W];
    assign peer_source = coherence.snoop_response == SNOOP_DIRTY ? coherence.snoop_line : ram[peer_index];

    for (genvar i = 0; i < NUM_LINES; i++) begin : reference_lines
        line_t initial_line;
        for (genvar w = 0; w < WORDS; w++) begin : initial_words
            assign initial_line[32 * w +: 32] = word_t'(reset_words[i][w]);
        end

        always_ff @(posedge clk) begin
            if (!n_rst) begin
                ram[i] <= initial_line;
                visible[i] <= initial_line;
            end
            else begin
                if (complete_beat && bus.data_write && bus_line == line_id_t'(i)) begin
                    ram[i][BEAT_W * bus_beat +: BEAT_W] <= bus.data_write_data;
                end
                if (published && line_of(publish_address) == line_id_t'(i)) begin
                    visible[i] <= put_word(visible[i], word_of(publish_address), publish_data);
                end
                if (complete_peer && peer_line == line_id_t'(i)) begin
                    if (peer_write) begin
                        ram[i] <= put_word(peer_source, peer_word, peer_data);
                        visible[i] <= put_word(visible[i], peer_word, peer_data);
                    end
                    else if (coherence.snoop_response == SNOOP_DIRTY) begin
                        ram[i] <= peer_source;
                    end
                end
            end
        end
    end

    logic [$clog2(ANSWER_BOUND + 2)-1:0] peer_age;
    logic notified;
    logic [NUM_LINES-1:0] invalidated;
    logic [NUM_LINES-1:0] read_shared;
    logic seen_store;
    line_t hart_line;
    word_t expected_load;
    assign hart_line = visible[ram_index_t'(line_of(hart.address))];
    assign expected_load = pending && pending_address == hart.address ?
        pending_data : hart_line[32 * word_of(hart.address) +: 32];

    for (genvar set_index = 0; set_index < NUM_SETS; set_index++) begin : lookup_sets
        for (genvar way = 0; way < DWAYS; way++) begin : ways
            word_t frame_address;
            cache_state_t frame_state;
            assign frame_address = {dut.metadata[set_index].frames[way].tag,
                DIDX_W'(set_index), {LINE_OFFSET_W{1'b0}}};
            assign frame_state = dut.metadata[set_index].frames[way].state;
            always_ff @(posedge clk) begin
                if (n_rst && complete_peer && frame_address == coherence.snoop_address) begin
                    if (peer_write) begin
                        invalidate_drops_residency: assert (frame_state == INVALID);
                    end
                    else begin
                        read_releases_ownership: assert (frame_state inside {INVALID, SHARED});
                    end
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!n_rst) begin
            peer_age <= '0;
            notified <= 0;
            invalidated <= '0;
            read_shared <= '0;
            seen_store <= 0;
        end
        else begin
            if (fabric_state == FABRIC_PEER) begin
                peer_age <= peer_age + 1'b1;
                if (hart.snooped) begin
                    notification_names_line: assert (line_of(hart.snooped_address) == peer_line &&
                        modeled_address(hart.snooped_address));
                    notified <= 1;
                end
                if (answer_held) begin
                    held_response_stable: assert (coherence.snoop_response == first_answer);
                    if (first_answer inside {SNOOP_CLEAN, SNOOP_DIRTY}) begin
                        held_line_stable: assert (coherence.snoop_line == first_supply);
                    end
                end
                if (peer_age == 0) begin
                    answer_is_registered: assert (coherence.snoop_response == SNOOP_PENDING);
                end
                if (peer_age == $bits(peer_age)'(ANSWER_BOUND)) begin
                    lookup_answers: assert (coherence.snoop_response != SNOOP_PENDING);
                end
            end
            else begin
                peer_age <= '0;
                notified <= 0;
            end
            if (complete_peer) begin
                peer_notified: assert (notified || hart.snooped);
                peer_reads_current_line: assert (peer_source == visible[peer_index]);
                if (coherence.snoop_response inside {SNOOP_CLEAN, SNOOP_DIRTY}) begin
                    supply_is_current: assert (coherence.snoop_line == visible[peer_index]);
                end
                if (invalidated[peer_index]) begin
                    invalidation_survives: assert (coherence.snoop_response == SNOOP_MISS);
                end
                if (read_shared[peer_index]) begin
                    read_downgrades: assert (coherence.snoop_response != SNOOP_DIRTY);
                end
                if (peer_write) begin
                    invalidated[peer_index] <= 1;
                end
                read_shared[peer_index] <= !peer_write;
            end
            if (complete_beat) begin
                cache_uses_modeled_lines: assert (modeled_address(bus.data_address));
                line_beats_in_order: assert (bus_beat == expected_beat && bus.data_mask == '1);
                if (fabric_state == FABRIC_LINE) begin
                    line_request_stable: assert (inflight_line == bus_line && inflight_request == coherence.request);
                end
                if (bus.data_write) begin
                    writeback_keeps_current_bytes: assert (bus.data_write_data ==
                        visible[bus_index][BEAT_W * bus_beat +: BEAT_W]);
                end
                if (bus.data_read && final_beat) begin
                    invalidated[bus_index] <= 0;
                end
            end
            if (published) begin
                read_shared[ram_index_t'(line_of(publish_address))] <= 0;
            end
            if (dut.queue_pop) begin
                drain_has_accepted_store: assert (pending && !accepted_store);
            end
            if (queued_store) begin
                queue_keeps_accepted_store: assert (!pending);
            end
            if (hart.read_enable && hart.hit) begin
                local_reads_current_word: assert (hart.read_data == expected_load);
            end
            if (hart.clean && hart.clean_done) begin
                clean_keeps_accepted_stores: assert (!pending && (fabric_state == FABRIC_PEER || ram == visible));
            end
            if (hart.lock && hart.lock_wait && $past(accepted_store || pending) &&
                    $past(hart.lock && !hart.lock_wait)) begin
                locked_store_reaches_line: assert (!pending);
            end
            if (accepted_store) begin
                seen_store <= 1;
            end
            no_error_on_successful_ram: assert (!hart.access_fault && !hart.writeback_failed);

            dirty_read: cover (complete_peer && !peer_write && coherence.snoop_response == SNOOP_DIRTY &&
                visible[peer_index] != ram[peer_index]);
            refill_waiting: cover (complete_peer && bus.data_read &&
                coherence.request inside {COHERENT_READ, COHERENT_READ_EXCLUSIVE});
            snoop_with_queued_store: cover (complete_peer && pending && line_of(pending_address) == peer_line);
            held_lock: cover (hart.write_enable && hart.hit && lock_held);
            dirty_invalidation: cover (complete_peer && peer_write && coherence.snoop_response == SNOOP_DIRTY);
            post_invalidate_lookup: cover (complete_peer && invalidated[peer_index]);
            lock_waits_for_queue: cover (lock_held && hart.lock && pending && !hart.lock_wait);
            dirty_writeback: cover (complete_beat && bus.data_write && visible[bus_index] != ram[bus_index]);
            clean_after_store: cover (hart.clean && hart.clean_done && seen_store);
        end
    end
endmodule
