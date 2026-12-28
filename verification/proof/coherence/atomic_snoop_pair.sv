`include "atomic_snoop_uarch_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "dcache_if.vh"
`include "dcache_uarch_pkg.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"

// Two allocating caches and the real fabric. In-order drivers issue overlapping
// accesses to two conflicting lines. The RAM target always completes a beat.
// Run: make prove source/caches/probed_data/component.toml CASE=pair_cover
module atomic_snoop_pair #(
    parameter int DATA_BITS = 2
) (
    input logic clk,
    input coherence_fixture_pkg::hart_choice_t [1:0] choice,
    input logic [1:0][DATA_BITS-1:0] hart_store_data,
    input logic [1:0][coherence_fixture_pkg::WORDS-1:0][DATA_BITS-1:0] reset_words
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    import coherence_pkg::*;
    import coherence_fixture_pkg::*;
    import dcache_uarch_pkg::*;

    logic n_rst = 0;
    always_ff @(posedge clk) begin
        n_rst <= 1;
    end

    cache_fabric_if bus[2]();
    coherent_bus_if coherence[2]();
    mmio_if no_master[1]();
    memory_port_if ram_port();
    atomic_snoop_bus fabric (
        .clk(clk), .n_rst(n_rst),
        .cache_bus(bus), .coherent(coherence), .masters(no_master), .ramif(ram_port)
    );
    assign no_master[0].clk = clk;
    assign no_master[0].n_rst = n_rst;
    assign no_master[0].valid = 0;
    assign no_master[0].write = 0;
    assign no_master[0].address = '0;
    assign no_master[0].write_data = '0;
    assign no_master[0].byte_enable = '0;

    line_t [1:0] ram;
    word_t [1:0][WORDS-1:0] visible;
    logic [1:0] publishes;
    word_t [1:0] publish_address;
    word_t [1:0] publish_data;
    logic [1:0] lock_held;
    word_t [1:0] lock_address;
    logic [1:0] dirty_answer;
    typedef logic [DTAG_W-1:0] tag_t;
    tag_t [1:0][NUM_SETS-1:0][DWAYS-1:0] tags;
    cache_state_t [1:0][NUM_SETS-1:0][DWAYS-1:0] states;

    for (genvar i = 0; i < 2; i++) begin : tiles
        dcache_if hart();
        coherence_hart #(.DATA_BITS(DATA_BITS)) driver (
            .clk(clk), .n_rst(n_rst), .choice(choice[i]), .store_data(hart_store_data[i]), .hart(hart)
        );
        dcache cache (
            .clk(clk), .n_rst(n_rst), .dcache(hart), .cache_bus(bus[i]), .coherence(coherence[i])
        );
        assign bus[i].instruction_read = 0;
        assign bus[i].instruction_address = '0;
        assign lock_held[i] = coherence[i].lock && !coherence[i].lock_wait;
        assign lock_address[i] = coherence[i].lock_address;
        assign dirty_answer[i] = coherence[i].snoop_command != SNOOP_NONE &&
            coherence[i].snoop_response == SNOOP_DIRTY;

        logic queued;
        word_t queued_address;
        word_t queued_data;
        logic accepted_store;
        word_t expected_load;
        assign accepted_store = hart.write_enable && hart.hit;
        assign publishes[i] = cache.queue_pop || (accepted_store && !cache.queue_push);
        assign publish_address[i] = cache.queue_pop ? queued_address : hart.address;
        assign publish_data[i] = cache.queue_pop ? queued_data : hart.write_data;
        assign expected_load = queued && hart.address == queued_address ? queued_data :
            visible[1'(line_of(hart.address))][word_of(hart.address)];

        always_ff @(posedge clk) begin
            if (!n_rst) begin
                queued <= 0;
            end
            else begin
                if (cache.queue_push) begin
                    queue_has_space: assert (accepted_store && !queued);
                    queued <= 1;
                    queued_address <= hart.address;
                    queued_data <= hart.write_data;
                end
                if (cache.queue_pop) begin
                    queued_store_exists: assert (queued && !accepted_store);
                    queued <= 0;
                end
                if (hart.read_enable && hart.hit) begin
                    read_returns_writes_in_visibility_order: assert (hart.read_data == expected_load);
                end
                no_error: assert (!hart.access_fault && !hart.writeback_failed);
            end
        end

        for (genvar set_index = 0; set_index < NUM_SETS; set_index++) begin : sets
            for (genvar way = 0; way < DWAYS; way++) begin : ways
                assign states[i][set_index][way] = cache.metadata[set_index].frames[way].state;
                assign tags[i][set_index][way] = cache.metadata[set_index].frames[way].tag;
            end
        end
    end

    for (genvar set_index = 0; set_index < NUM_SETS; set_index++) begin : sets
        for (genvar a = 0; a < DWAYS; a++) begin : first_way
            for (genvar b = 0; b < DWAYS; b++) begin : second_way
                always_ff @(posedge clk) begin
                    if (n_rst && tags[0][set_index][a] == tags[1][set_index][b] &&
                            states[0][set_index][a] != INVALID && states[1][set_index][b] != INVALID) begin
                        shared_when_both_resident: assert (states[0][set_index][a] == SHARED &&
                            states[1][set_index][b] == SHARED);
                    end
                end
            end
        end
    end

    logic ram_index;
    line_beat_t beat;
    line_t expected_line;
    assign ram_index = 1'(line_of(ram_port.address));
    assign beat = line_beat(ram_port.address);
    assign expected_line = visible[ram_index];
    assign ram_port.complete = n_rst && ram_port.valid;
    assign ram_port.error = 0;
    assign ram_port.read_data = ram[ram_index][BEAT_W * beat +: BEAT_W];

    for (genvar i = 0; i < 2; i++) begin : model_lines
        word_t [WORDS-1:0] initial_words;
        for (genvar w = 0; w < WORDS; w++) begin : initial_word
            assign initial_words[w] = word_t'(reset_words[i][w]);
        end

        always_ff @(posedge clk) begin
            if (!n_rst) begin
                visible[i] <= initial_words;
                ram[i] <= initial_words;
            end
            else begin
                for (int tile = 0; tile < 2; tile++) begin
                    if (publishes[tile] && line_of(publish_address[tile]) == line_id_t'(i)) begin
                        visible[i][word_of(publish_address[tile])] <= publish_data[tile];
                    end
                end
                if (ram_port.complete && ram_port.operation == MEMORY_WRITE && ram_index == 1'(i)) begin
                    ram[i][BEAT_W * beat +: BEAT_W] <= ram_port.write_data;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (n_rst) begin
            at_most_one_dirty_answer: assert ($onehot0(dirty_answer));
            if (&lock_held) begin
                locks_exclude_one_another: assert (line_of(lock_address[0]) != line_of(lock_address[1]));
            end
            if (&publishes) begin
                one_writer_per_line: assert (line_of(publish_address[0]) != line_of(publish_address[1]));
            end
            if (ram_port.complete) begin
                target_uses_modeled_addresses: assert ((ram_port.address & ~word_t'(LINE_BYTES - 1)) ==
                    address_of(line_of(ram_port.address)) && line_of(ram_port.address) < 2);
                if (ram_port.operation == MEMORY_WRITE) begin
                    writeback_has_current_bytes: assert (ram_port.byte_enable == '1 &&
                        ram_port.write_data == expected_line[BEAT_W * beat +: BEAT_W]);
                end
            end
            dirty_peer: cover (|dirty_answer);
        end
    end
endmodule
