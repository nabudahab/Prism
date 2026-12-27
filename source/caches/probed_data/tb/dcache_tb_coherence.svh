// Each environment selects caches and a bus by their parameters, then starts from
// reset with its own RAM model and counters. The commit scoreboard checks
// ownership, peer data and visibility across cache protocols and queue depths.
// Hart models raise line locks and hold LR reservations that a snooped lookup of the
// reserved line clears (dcache_if.vh). Lock trials check that a hart's lock takes effect
// only after the line transactions of its retired stores, including a store held behind
// a peer's lock, that atomics on each other's retired-store lines finish, that two locks
// never hold one line together, and that a queued SC store whose refill fails is
// reported and ends its lock. Reservation trials check that a peer store to an evicted
// reserved line fails the SC and keeps its data.
// Trials 0..3 use MESI, 4..7 use MSI and 8..11 alternate MSI and MESI.
// Each group crosses two or three caches with memory or peer clean-line supply.
// Trials 12..23 repeat the matrix with a four-entry store queue.
// Run: make sim source/caches/probed_data/component.toml BENCH=dcache_tb

        localparam int FIRST_ENV = CASE < 0 ? 0 : CASE;
        localparam int LAST_ENV = CASE < 0 ? 23 : CASE;
        localparam int MAX_TILES = 3;
        localparam int BUS_VARIANTS = 4;
        localparam int CACHE_VARIANTS = 4;
        localparam int RANDOM_ACCESSES = 4000;
        int environment_index = FIRST_ENV;
        int num_tiles;
        bit clean_line_source;
        int protocol_trial;
        int depth;
        string protocols;
        longint limit;
        time environment_start;
        logic [MAX_TILES-1:0] tile_mask;
        assign coherence_done = finished;
        assign coherence_skipped = skipped;
        bit [23:0] finished;
        wire running = !finished[environment_index];
        bit [23:0] skipped;

        int bus_index;
        assign bus_index = environment_index % BUS_VARIANTS;
        int cache_index[MAX_TILES];
        for (genvar tile = 0; tile < MAX_TILES; tile++) begin : cache_selection
            assign cache_index[tile] = cache_variant(environment_index, tile);
        end

        import coherence_pkg::*;
        import memory_bus_pkg::*;
        import core_memory_pkg::*;
        import dcache_uarch_pkg::*;
        import atomic_snoop_uarch_pkg::*;

        coherence_protocol_t cache_protocol[MAX_TILES];
        wire coherence_protocol_t variant_protocol[CACHE_VARIANTS][MAX_TILES];

        function automatic cache_state_t clean_owned_state(input int tile);
            return cache_protocol[tile] == MSI ? SHARED : EXCLUSIVE;
        endfunction

        localparam logic [31:0] BASE = memory_map_pkg::RAM_BASE;
        localparam logic [31:0] IO_BASE = memory_map_pkg::MMIO_BASE;
        localparam int TEST_LINES = 24;
        localparam int SET_STRIDE = NUM_SETS * 16; // Equal set index, a different tag.
        // Isolated lines start above the thrash lines' three set strides.
        localparam longint ISOLATED_BASE = 3 * SET_STRIDE_BYTES > 'h1000 ? 3 * SET_STRIDE_BYTES : 'h1000;
        // Bytes from BASE that the selected trials reach: random stress uses
        // the six thrash lines, the other trials use the test lines, and the error
        // trials also reach two set strides past isolated line 12.
        localparam longint THRASH_SPAN = 2 * SET_STRIDE_BYTES + 2 * 16;
        localparam longint TEST_LINES_SPAN = ISOLATED_BASE + (longint'(TEST_LINES) - 6) * 16;
        localparam longint ERROR_TRIALS_SPAN = ISOLATED_BASE + 6 * 16 + 2 * SET_STRIDE_BYTES + 16;

        // Mirror the bus phase encoding and names for transaction counts and diagnostics.
        typedef enum logic [3:0] {
            IDLE,
            FETCH,
            UNCACHED,
            WRITEBACK_LOW,
            WRITEBACK_HIGH,
            SNOOP,
            READ_LOW,
            READ_HIGH,
            FLUSH_LOW,
            FLUSH_HIGH,
            TRANSFER_LOW,
            TRANSFER_HIGH,
            DRAIN_LOW,
            DRAIN_HIGH,
            LOCK
        } bus_phase_t;

        logic clk = 1'b0;
        logic n_rst = 1'b0;
        always #5 begin
            clk = !clk;
        end

        memory_port_if model_ram();
        bus_phase_t bus_state;
        int bus_owner;
        wire bus_phase_t variant_bus_state[BUS_VARIANTS];
        wire int variant_bus_owner[BUS_VARIANTS];

        assign bus_state = variant_bus_state[bus_index];
        assign bus_owner = variant_bus_owner[bus_index];
        wire bus_ram_valid[BUS_VARIANTS];
        assign coherence.model_ram.valid = bus_ram_valid[bus_index];
        wire memory_operation_t bus_ram_operation[BUS_VARIANTS];
        assign coherence.model_ram.operation = bus_ram_operation[bus_index];
        wire word_t bus_ram_address[BUS_VARIANTS];
        assign coherence.model_ram.address = bus_ram_address[bus_index];
        wire byte_mask_t bus_ram_byte_enable[BUS_VARIANTS];
        assign coherence.model_ram.byte_enable = bus_ram_byte_enable[bus_index];
        wire beat_t bus_ram_write_data[BUS_VARIANTS];
        assign coherence.model_ram.write_data = bus_ram_write_data[bus_index];

        logic [MAX_TILES-1:0] probe;
        logic [MAX_TILES-1:0] driven_probe;
        logic [MAX_TILES-1:0][31:0] probe_address;
        logic [MAX_TILES-1:0][31:0] driven_probe_address;
        access_size_t [MAX_TILES-1:0] probe_size;
        access_size_t [MAX_TILES-1:0] driven_probe_size;
        logic [MAX_TILES-1:0] reading;
        logic [MAX_TILES-1:0] driven_reading;
        logic [MAX_TILES-1:0] writing;
        logic [MAX_TILES-1:0] driven_writing;
        logic [MAX_TILES-1:0][31:0] address;
        logic [MAX_TILES-1:0][31:0] driven_address;
        logic [MAX_TILES-1:0][31:0] write_data;
        logic [MAX_TILES-1:0][31:0] driven_write_data;
        access_size_t [MAX_TILES-1:0] size;
        access_size_t [MAX_TILES-1:0] driven_size;
        logic [MAX_TILES-1:0] halt;
        logic [MAX_TILES-1:0] driven_halt;
        logic [MAX_TILES-1:0] clean;
        logic [MAX_TILES-1:0] driven_clean;
        logic [MAX_TILES-1:0] locking; // Hart lock; address holds the locked word meanwhile.
        logic [MAX_TILES-1:0] driven_locking;
        logic [MAX_TILES-1:0] lock_wait;
        wire [MAX_TILES-1:0] cache_lock_wait[CACHE_VARIANTS];
        coherent_request_t line_request[MAX_TILES];
        wire coherent_request_t cache_line_request[CACHE_VARIANTS][MAX_TILES];
        logic [MAX_TILES-1:0] snooped;
        wire [MAX_TILES-1:0] cache_snooped[CACHE_VARIANTS];
        logic [31:0] snooped_address[MAX_TILES];
        wire [31:0] cache_snooped_address[CACHE_VARIANTS][MAX_TILES];
        logic [MAX_TILES-1:0] fetching;
        logic [MAX_TILES-1:0] driven_fetching;
        logic [MAX_TILES-1:0] hit;
        wire [MAX_TILES-1:0] cache_hit[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] fault;
        wire [MAX_TILES-1:0] cache_fault[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] flushed;
        wire [MAX_TILES-1:0] cache_flushed[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] clean_done;
        wire [MAX_TILES-1:0] cache_clean_done[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] writeback_failed;
        wire [MAX_TILES-1:0] cache_writeback_failed[CACHE_VARIANTS];
        logic [31:0] failed_line[MAX_TILES];
        wire [31:0] cache_failed_line[CACHE_VARIANTS][MAX_TILES];
        logic [31:0] read_data[MAX_TILES];
        wire [31:0] cache_read_data[CACHE_VARIANTS][MAX_TILES];
        bus_request_t request[MAX_TILES];
        wire bus_request_t bus_request[BUS_VARIANTS][MAX_TILES];
        assign request = bus_request[bus_index];
        logic [31:0] request_address[MAX_TILES];
        wire [31:0] cache_request_address[CACHE_VARIANTS][MAX_TILES];
        logic [MAX_TILES-1:0] request_wait;
        wire [MAX_TILES-1:0] bus_request_wait[BUS_VARIANTS];
        assign request_wait = bus_request_wait[bus_index];
        logic [MAX_TILES-1:0] request_error;
        wire [MAX_TILES-1:0] bus_request_error[BUS_VARIANTS];
        assign request_error = bus_request_error[bus_index];
        snoop_command_t snoop_command[MAX_TILES];
        wire snoop_command_t cache_snoop_command[CACHE_VARIANTS][MAX_TILES];
        logic [31:0] snoop_address[MAX_TILES];
        wire [31:0] cache_snoop_address[CACHE_VARIANTS][MAX_TILES];
        logic [MAX_TILES-1:0] abort_request;
        wire [MAX_TILES-1:0] cache_abort_request[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] snoop_lookup;
        wire [MAX_TILES-1:0] cache_snoop_lookup[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] snoop_request; // the registered command asks for a lookup
        wire [MAX_TILES-1:0] cache_snoop_request[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] probe_taken; // the hart probe prepares MEM's next access this edge
        wire [MAX_TILES-1:0] cache_probe_taken[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] fetch_wait;
        wire [MAX_TILES-1:0] bus_fetch_wait[BUS_VARIANTS];
        assign fetch_wait = bus_fetch_wait[bus_index];
        dcache_state_t controller[MAX_TILES];
        wire dcache_state_t cache_controller[CACHE_VARIANTS][MAX_TILES];
        cache_state_t frame_state[MAX_TILES][NUM_SETS][2];
        wire cache_state_t cache_frame_state[CACHE_VARIANTS][MAX_TILES][NUM_SETS][2];
        logic [DTAG_W-1:0] frame_tag[MAX_TILES][NUM_SETS][2];
        wire [DTAG_W-1:0] cache_frame_tag[CACHE_VARIANTS][MAX_TILES][NUM_SETS][2];
        logic [127:0] frame_data[MAX_TILES][NUM_SETS][2];
        wire [127:0] cache_frame_data[CACHE_VARIANTS][MAX_TILES][NUM_SETS][2];
        logic partial_fill[MAX_TILES][NUM_SETS][2];
        wire cache_partial_fill[CACHE_VARIANTS][MAX_TILES][NUM_SETS][2];
        logic [MAX_TILES-1:0] queue_push;
        wire [MAX_TILES-1:0] cache_queue_push[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] queue_pop;
        wire [MAX_TILES-1:0] cache_queue_pop[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] queue_empty;
        wire [MAX_TILES-1:0] cache_queue_empty[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] forwarding;
        wire [MAX_TILES-1:0] cache_forwarding[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] draining;
        wire [MAX_TILES-1:0] cache_draining[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] drain_done;
        wire [MAX_TILES-1:0] cache_drain_done[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] beat_failed;
        wire [MAX_TILES-1:0] cache_beat_failed[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] visible_store;
        wire [MAX_TILES-1:0] cache_visible_store[CACHE_VARIANTS];
        logic [MAX_TILES-1:0][31:0] visible_address;
        wire [MAX_TILES-1:0][31:0] cache_visible_address[CACHE_VARIANTS];
        logic [MAX_TILES-1:0][31:0] visible_data;
        wire [MAX_TILES-1:0][31:0] cache_visible_data[CACHE_VARIANTS];
        access_size_t visible_size[MAX_TILES];
        wire access_size_t cache_visible_size[CACHE_VARIANTS][MAX_TILES];
        logic [MAX_TILES-1:0] queued_upgrade;
        wire [MAX_TILES-1:0] cache_queued_upgrade[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] drain_abort;
        wire [MAX_TILES-1:0] cache_drain_abort[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] refill_probe_repair;
        wire [MAX_TILES-1:0] cache_refill_probe_repair[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] snoop_probe_repair;
        wire [MAX_TILES-1:0] cache_snoop_probe_repair[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] supply_probe_overlap;
        wire [MAX_TILES-1:0] cache_supply_probe_overlap[CACHE_VARIANTS];
        logic [MAX_TILES-1:0] upgrade_complete;
        wire [MAX_TILES-1:0] cache_upgrade_complete[CACHE_VARIANTS];
        // The unused third position contributes no completion bits in two-tile trials.
        for (genvar tile = 0; tile < MAX_TILES; tile++) begin : selected_observations
            assign cache_protocol[tile] = variant_protocol[cache_index[tile]][tile];
            assign lock_wait[tile] = tile_mask[tile] ? cache_lock_wait[cache_index[tile]][tile] : '0;
            assign line_request[tile] = cache_line_request[cache_index[tile]][tile];
            assign snooped[tile] = tile_mask[tile] ? cache_snooped[cache_index[tile]][tile] : '0;
            assign snooped_address[tile] = cache_snooped_address[cache_index[tile]][tile];
            assign hit[tile] = tile_mask[tile] ? cache_hit[cache_index[tile]][tile] : '0;
            assign fault[tile] = tile_mask[tile] ? cache_fault[cache_index[tile]][tile] : '0;
            assign flushed[tile] = tile_mask[tile] ? cache_flushed[cache_index[tile]][tile] : '0;
            assign clean_done[tile] = tile_mask[tile] ? cache_clean_done[cache_index[tile]][tile] : '0;
            assign writeback_failed[tile] = tile_mask[tile] ? cache_writeback_failed[cache_index[tile]][tile] : '0;
            assign failed_line[tile] = cache_failed_line[cache_index[tile]][tile];
            assign read_data[tile] = cache_read_data[cache_index[tile]][tile];
            assign request_address[tile] = cache_request_address[cache_index[tile]][tile];
            assign snoop_command[tile] = cache_snoop_command[cache_index[tile]][tile];
            assign snoop_address[tile] = cache_snoop_address[cache_index[tile]][tile];
            assign abort_request[tile] = tile_mask[tile] ? cache_abort_request[cache_index[tile]][tile] : '0;
            assign snoop_lookup[tile] = tile_mask[tile] ? cache_snoop_lookup[cache_index[tile]][tile] : '0;
            assign snoop_request[tile] = tile_mask[tile] ? cache_snoop_request[cache_index[tile]][tile] : '0;
            assign probe_taken[tile] = tile_mask[tile] ? cache_probe_taken[cache_index[tile]][tile] : '0;
            assign controller[tile] = cache_controller[cache_index[tile]][tile];
            assign frame_state[tile] = cache_frame_state[cache_index[tile]][tile];
            assign frame_tag[tile] = cache_frame_tag[cache_index[tile]][tile];
            assign frame_data[tile] = cache_frame_data[cache_index[tile]][tile];
            assign partial_fill[tile] = cache_partial_fill[cache_index[tile]][tile];
            assign queue_push[tile] = tile_mask[tile] ? cache_queue_push[cache_index[tile]][tile] : '0;
            assign queue_pop[tile] = tile_mask[tile] ? cache_queue_pop[cache_index[tile]][tile] : '0;
            assign queue_empty[tile] = tile_mask[tile] ? cache_queue_empty[cache_index[tile]][tile] : '0;
            assign forwarding[tile] = tile_mask[tile] ? cache_forwarding[cache_index[tile]][tile] : '0;
            assign draining[tile] = tile_mask[tile] ? cache_draining[cache_index[tile]][tile] : '0;
            assign drain_done[tile] = tile_mask[tile] ? cache_drain_done[cache_index[tile]][tile] : '0;
            assign beat_failed[tile] = tile_mask[tile] ? cache_beat_failed[cache_index[tile]][tile] : '0;
            assign visible_store[tile] = tile_mask[tile] ? cache_visible_store[cache_index[tile]][tile] : '0;
            assign visible_address[tile] = tile_mask[tile] ? cache_visible_address[cache_index[tile]][tile] : '0;
            assign visible_data[tile] = tile_mask[tile] ? cache_visible_data[cache_index[tile]][tile] : '0;
            assign visible_size[tile] = cache_visible_size[cache_index[tile]][tile];
            assign queued_upgrade[tile] = tile_mask[tile] ? cache_queued_upgrade[cache_index[tile]][tile] : '0;
            assign drain_abort[tile] = tile_mask[tile] ? cache_drain_abort[cache_index[tile]][tile] : '0;
            assign refill_probe_repair[tile] = tile_mask[tile] ? cache_refill_probe_repair[cache_index[tile]][tile] : '0;
            assign snoop_probe_repair[tile] = tile_mask[tile] ? cache_snoop_probe_repair[cache_index[tile]][tile] : '0;
            assign supply_probe_overlap[tile] = tile_mask[tile] ? cache_supply_probe_overlap[cache_index[tile]][tile] : '0;
            assign upgrade_complete[tile] = tile_mask[tile] ? cache_upgrade_complete[cache_index[tile]][tile] : '0;
        end

        typedef struct packed {
            logic [31:0] address;
            logic [31:0] data;
            access_size_t size;
        } queued_store_t;
        queued_store_t private_stores[MAX_TILES][4];
        int private_count[MAX_TILES];
        int queued_upgrades = 0;
        int drain_aborts = 0;
        int forwarding_peer_writes = 0;
        int refill_probe_repairs = 0;
        int snoop_probe_repairs = 0;
        int supply_probe_overlaps = 0; // Supplying lookup edges whose read port serves a hart probe.

        // Select the bus and cache variants independently. The mux introduces
        // no additional sampling edge between the cache and fabric interfaces.
        wire cache_to_bus_data_read[CACHE_VARIANTS][MAX_TILES];
        wire cache_to_bus_data_write[CACHE_VARIANTS][MAX_TILES];
        wire word_t cache_to_bus_data_address[CACHE_VARIANTS][MAX_TILES];
        wire byte_mask_t cache_to_bus_data_mask[CACHE_VARIANTS][MAX_TILES];
        wire beat_t cache_to_bus_data_write_data[CACHE_VARIANTS][MAX_TILES];
        wire coherent_request_t cache_to_bus_request[CACHE_VARIANTS][MAX_TILES];
        wire snoop_response_t cache_to_bus_snoop_response[CACHE_VARIANTS][MAX_TILES];
        wire beat_t [LINE_BEATS-1:0] cache_to_bus_snoop_line[CACHE_VARIANTS][MAX_TILES];
        wire cache_to_bus_lock[CACHE_VARIANTS][MAX_TILES];
        wire word_t cache_to_bus_lock_address[CACHE_VARIANTS][MAX_TILES];
        wire bus_to_cache_data_wait[BUS_VARIANTS][MAX_TILES];
        wire bus_to_cache_data_error[BUS_VARIANTS][MAX_TILES];
        wire beat_t bus_to_cache_data_read_data[BUS_VARIANTS][MAX_TILES];
        wire bus_to_cache_shared[BUS_VARIANTS][MAX_TILES];
        wire bus_to_cache_upgrade_wait[BUS_VARIANTS][MAX_TILES];
        wire snoop_command_t bus_to_cache_snoop_command[BUS_VARIANTS][MAX_TILES];
        wire word_t bus_to_cache_snoop_address[BUS_VARIANTS][MAX_TILES];
        wire bus_to_cache_lock_wait[BUS_VARIANTS][MAX_TILES];

        // One bus for each tile count and clean-line source.
        for (genvar variant = 0; variant < BUS_VARIANTS; variant++) begin : buses
            localparam int NUM_TILES = 2 + variant / 2;
            localparam bit CLEAN_LINE_SOURCE = 1'(variant % 2);
            if (CASE < 0 || CASE % BUS_VARIANTS == variant) begin : device
                wire selected = bus_index == variant && running;
                wire bus_clk = clk && selected;
                wire bus_n_rst = n_rst && selected;
                cache_fabric_if cache_bus[NUM_TILES]();
                coherent_bus_if coherent[NUM_TILES]();
                memory_port_if ramif();
                mmio_if masters[1](); // The bus has no master; its one port stays idle.
                assign masters[0].valid = 1'b0;
                atomic_snoop_bus #(.NUM_TILES(NUM_TILES),
                    .CLEAN_LINE_SOURCE(clean_line_source_t'(CLEAN_LINE_SOURCE)))
                    bus(bus_clk, bus_n_rst, cache_bus, coherent, masters, ramif);

                assign variant_bus_state[variant] = bus_phase_t'(bus.state);
                assign variant_bus_owner[variant] = int'(bus.owner);
                assign bus_ram_valid[variant] = ramif.valid;
                assign bus_ram_operation[variant] = ramif.operation;
                assign bus_ram_address[variant] = ramif.address;
                assign bus_ram_byte_enable[variant] = ramif.byte_enable;
                assign bus_ram_write_data[variant] = ramif.write_data;
                assign ramif.read_data = selected ? coherence.model_ram.read_data : '0;
                assign ramif.complete = selected ? coherence.model_ram.complete : '0;
                assign ramif.error = selected ? coherence.model_ram.error : '0;

                for (genvar tile = 0; tile < MAX_TILES; tile++) begin : tiles
                    if (tile < NUM_TILES) begin : attached
                        assign cache_bus[tile].data_read = selected ? cache_to_bus_data_read[cache_index[tile]][tile] : '0;
                        assign cache_bus[tile].data_write = selected ? cache_to_bus_data_write[cache_index[tile]][tile] : '0;
                        assign cache_bus[tile].data_address = selected ? cache_to_bus_data_address[cache_index[tile]][tile] : '0;
                        assign cache_bus[tile].data_mask = selected ? cache_to_bus_data_mask[cache_index[tile]][tile] : '0;
                        assign cache_bus[tile].data_write_data = selected ? cache_to_bus_data_write_data[cache_index[tile]][tile] : '0;
                        assign coherent[tile].request = selected ? cache_to_bus_request[cache_index[tile]][tile] : COHERENT_NONE;
                        assign coherent[tile].snoop_response = selected ? cache_to_bus_snoop_response[cache_index[tile]][tile] : SNOOP_PENDING;
                        assign coherent[tile].snoop_line = selected ? cache_to_bus_snoop_line[cache_index[tile]][tile] : '0;
                        assign coherent[tile].lock = selected ? cache_to_bus_lock[cache_index[tile]][tile] : '0;
                        assign coherent[tile].lock_address = selected ? cache_to_bus_lock_address[cache_index[tile]][tile] : '0;
                        assign bus_to_cache_data_wait[variant][tile] = cache_bus[tile].data_wait;
                        assign bus_to_cache_data_error[variant][tile] = cache_bus[tile].data_error;
                        assign bus_to_cache_data_read_data[variant][tile] = cache_bus[tile].data_read_data;
                        assign bus_to_cache_shared[variant][tile] = coherent[tile].shared;
                        assign bus_to_cache_upgrade_wait[variant][tile] = coherent[tile].upgrade_wait;
                        assign bus_to_cache_snoop_command[variant][tile] = coherent[tile].snoop_command;
                        assign bus_to_cache_snoop_address[variant][tile] = coherent[tile].snoop_address;
                        assign bus_to_cache_lock_wait[variant][tile] = coherent[tile].lock_wait;

                        assign cache_bus[tile].instruction_read = selected && driven_fetching[tile];
                        assign cache_bus[tile].instruction_address = BASE + 32'h6000 + 32'(tile * 8);
                        assign bus_request[variant][tile] = bus.requests[tile];
                        assign bus_request_wait[variant][tile] = bus.requests[tile] == BUS_UPGRADE ?
                            coherent[tile].upgrade_wait : cache_bus[tile].data_wait;
                        assign bus_request_error[variant][tile] = cache_bus[tile].data_error;
                        assign bus_fetch_wait[variant][tile] = cache_bus[tile].instruction_wait;
                    end
                    else begin : absent
                        assign bus_to_cache_data_wait[variant][tile] = '0;
                        assign bus_to_cache_data_error[variant][tile] = '0;
                        assign bus_to_cache_data_read_data[variant][tile] = '0;
                        assign bus_to_cache_shared[variant][tile] = '0;
                        assign bus_to_cache_upgrade_wait[variant][tile] = '0;
                        assign bus_to_cache_snoop_command[variant][tile] = SNOOP_NONE;
                        assign bus_to_cache_snoop_address[variant][tile] = '0;
                        assign bus_to_cache_lock_wait[variant][tile] = '0;

                        assign bus_request[variant][tile] = BUS_IDLE;
                        assign bus_request_wait[variant][tile] = 0;
                        assign bus_request_error[variant][tile] = 0;
                        assign bus_fetch_wait[variant][tile] = 0;
                    end
                end
            end
        end

        // One cache for each queue depth and protocol at each tile position.
        // CASE elaborates only the settings used by the selected environment.
        for (genvar variant = 0; variant < CACHE_VARIANTS; variant++) begin : caches
            localparam int DEPTH = variant < 2 ? 0 : 4;
            localparam coherence_protocol_t PROTOCOL = variant % 2 == 0 ? MESI : MSI;
            for (genvar tile = 0; tile < MAX_TILES; tile++) begin : tiles
                if (CASE < 0 || (tile < 2 + (CASE % 4) / 2 && cache_variant(CASE, tile) == variant)) begin : device
                    wire selected = cache_index[tile] == variant && tile_mask[tile] && running;
                    wire cache_clk = clk && selected;
                    wire cache_n_rst = n_rst && selected;
                    cache_fabric_if cache_bus();
                    coherent_bus_if coherent();
                    dcache_if hart();
                    dcache #(.STORE_QUEUE_SIZE(DEPTH), .COHERENCE_PROTOCOL(PROTOCOL))
                        cache(cache_clk, cache_n_rst, hart, cache_bus, coherent);
                    `DCACHE_QUEUE_CHECK(cache, hart, DEPTH, cache_clk, cache_n_rst)

                    assign variant_protocol[variant][tile] = PROTOCOL;
                    assign cache_queue_push[variant][tile] = cache.queue_push;
                    assign cache_queue_pop[variant][tile] = cache.queue_pop;
                    assign cache_queue_empty[variant][tile] = cache.queue_empty;
                    assign cache_forwarding[variant][tile] = cache.forward_load;
                    assign cache_draining[variant][tile] = cache.draining;
                    assign cache_drain_done[variant][tile] = cache.drain_done;
                    assign cache_beat_failed[variant][tile] = cache.failed_fill || cache.failed_writeback;
                    assign cache_visible_store[variant][tile] = cache.store_write || (cache.drain_done && !cache.failed_fill) ||
                        (hart.hit && hart.write_enable && cache.uncached);
                    assign cache_visible_address[variant][tile] = cache.drain_hit || cache.upgrade_merge || cache.draining ? 32'(cache.head_addr) : (selected ? address[tile] : '0);
                    assign cache_visible_data[variant][tile] = cache.drain_hit || cache.upgrade_merge || cache.draining ? cache.head_data : (selected ? write_data[tile] : '0);
                    assign cache_visible_size[variant][tile] = cache.drain_hit || cache.upgrade_merge || cache.draining ? cache.head_size : (selected ? size[tile] : ACCESS_WORD);
                    assign cache_queued_upgrade[variant][tile] = DEPTH > 0 && cache.capture_upgrade;
                    assign cache_drain_abort[variant][tile] = cache.draining && cache.snoop_abort;
                    assign cache_refill_probe_repair[variant][tile] = cache.drain_done && hart.probe_accept &&
                        cache.probe_addr.idx == cache.miss_addr.idx;
                    assign cache_snoop_probe_repair[variant][tile] = cache.snoop_drop && hart.probe_accept &&
                        cache.probe_addr.idx == cache.snoop_addr.idx;
                    assign cache_supply_probe_overlap[variant][tile] = cache.snoop_supply && cache.probe_taken;
                    assign cache_upgrade_complete[variant][tile] = cache.upgrade_complete;
                    assign hart.probe_accept = selected ? driven_probe[tile] : '0;
                    assign hart.probe_address = selected ? driven_probe_address[tile] : '0;
                    assign hart.probe_size = selected ? driven_probe_size[tile] : ACCESS_WORD;
                    assign hart.read_enable = selected ? driven_reading[tile] : '0;
                    assign hart.write_enable = selected ? driven_writing[tile] : '0;
                    assign hart.lock = selected ? driven_locking[tile] : '0;
                    assign hart.size = selected ? driven_size[tile] : ACCESS_WORD;
                    assign hart.address = selected ? driven_address[tile] : '0;
                    assign hart.write_data = selected ? driven_write_data[tile] : '0;
                    assign hart.halt = selected ? driven_halt[tile] : '0;
                    assign hart.clean = selected ? driven_clean[tile] : '0;
                    assign cache_hit[variant][tile] = hart.hit;
                    assign cache_fault[variant][tile] = hart.access_fault;
                    assign cache_read_data[variant][tile] = hart.read_data;
                    assign cache_flushed[variant][tile] = hart.flushed;
                    assign cache_clean_done[variant][tile] = hart.clean_done;
                    assign cache_writeback_failed[variant][tile] = hart.writeback_failed;
                    assign cache_failed_line[variant][tile] = hart.writeback_failed_line;
                    assign cache_lock_wait[variant][tile] = hart.lock_wait;
                    assign cache_line_request[variant][tile] = coherent.request;
                    assign cache_snooped[variant][tile] = hart.snooped;
                    assign cache_snooped_address[variant][tile] = hart.snooped_address;
                    assign cache_request_address[variant][tile] = cache_bus.data_address;
                    // The cache registers each bus command and acts on it one edge later.
                    assign cache_snoop_command[variant][tile] = cache.snoop_command_r;
                    assign cache_snoop_address[variant][tile] = cache.snoop_address_r;
                    assign cache_abort_request[variant][tile] = cache.snoop_abort;
                    assign cache_snoop_lookup[variant][tile] = cache.snoop_lookup;
                    assign cache_snoop_request[variant][tile] = cache.snoop_request;
                    assign cache_probe_taken[variant][tile] = cache.probe_taken;
                    assign cache_controller[variant][tile] = cache.state;
                    assign cache_to_bus_data_read[variant][tile] = cache_bus.data_read;
                    assign cache_to_bus_data_write[variant][tile] = cache_bus.data_write;
                    assign cache_to_bus_data_address[variant][tile] = cache_bus.data_address;
                    assign cache_to_bus_data_mask[variant][tile] = cache_bus.data_mask;
                    assign cache_to_bus_data_write_data[variant][tile] = cache_bus.data_write_data;
                    assign cache_to_bus_request[variant][tile] = coherent.request;
                    assign cache_to_bus_snoop_response[variant][tile] = coherent.snoop_response;
                    assign cache_to_bus_snoop_line[variant][tile] = coherent.snoop_line;
                    assign cache_to_bus_lock[variant][tile] = coherent.lock;
                    assign cache_to_bus_lock_address[variant][tile] = coherent.lock_address;
                    assign cache_bus.data_wait = selected ? bus_to_cache_data_wait[bus_index][tile] : '0;
                    assign cache_bus.data_error = selected ? bus_to_cache_data_error[bus_index][tile] : '0;
                    assign cache_bus.data_read_data = selected ? bus_to_cache_data_read_data[bus_index][tile] : '0;
                    assign coherent.shared = selected ? bus_to_cache_shared[bus_index][tile] : '0;
                    assign coherent.upgrade_wait = selected ? bus_to_cache_upgrade_wait[bus_index][tile] : '0;
                    assign coherent.snoop_command = selected ? bus_to_cache_snoop_command[bus_index][tile] : SNOOP_NONE;
                    assign coherent.snoop_address = selected ? bus_to_cache_snoop_address[bus_index][tile] : '0;
                    assign coherent.lock_wait = selected ? bus_to_cache_lock_wait[bus_index][tile] : '0;

                    for (genvar set_index = 0; set_index < NUM_SETS; set_index++) begin : sets
                        for (genvar way = 0; way < 2; way++) begin : ways
                            assign cache_frame_state[variant][tile][set_index][way] = cache.cache[set_index].frames[way].state;
                            assign cache_frame_tag[variant][tile][set_index][way] = cache.cache[set_index].frames[way].tag;
                            assign cache_frame_data[variant][tile][set_index][way] = cache.cache[set_index].frames[way].data;
                            assign cache_partial_fill[variant][tile][set_index][way] = cache.state == DCACHE_FILL_HIGH &&
                                cache.miss_addr.idx == set_index && cache.victim_way == way;
                        end
                    end
                end
            end
        end

        // Drive after falling-edge stimulus, before the next sampling edge.
        always @(negedge clk) begin
            #1;
            driven_probe = probe;
            driven_probe_address = probe_address;
            driven_probe_size = probe_size;
            driven_reading = reading;
            driven_writing = writing;
            driven_locking = locking;
            driven_size = size;
            driven_address = address;
            driven_write_data = write_data;
            driven_halt = halt;
            driven_clean = clean;
            driven_fetching = fetching;
        end

        logic [31:0] granted_line[MAX_TILES];
        always @(posedge clk) begin
            logic [MAX_TILES-1:0] completed_upgrades;
            if (n_rst) begin
                for (int tile = 0; tile < num_tiles; tile++) begin
                    queued_upgrades += int'(queued_upgrade[tile]);
                    drain_aborts += int'(drain_abort[tile]);
                    refill_probe_repairs += int'(refill_probe_repair[tile]);
                    snoop_probe_repairs += int'(snoop_probe_repair[tile]);
                    supply_probe_overlaps += int'(supply_probe_overlap[tile]);
                    if (request[tile] == BUS_UPGRADE && !request_wait[tile]) begin
                        granted_line[tile] = request_address[tile];
                    end
                end
                completed_upgrades = upgrade_complete;
                if (|completed_upgrades) begin
                    // The cache acquires a granted line on the edge after the grant.
                    #1;
                    for (int tile = 0; tile < num_tiles; tile++) begin
                        if (completed_upgrades[tile]) begin
                            expect_state(tile, granted_line[tile], depth > 0 || cache_protocol[tile] == MSI ? MODIFIED : EXCLUSIVE);
                        end
                    end
                end
            end
        end

        // The first six lines thrash two sets; other lines isolate directed trials.
        function automatic logic [31:0] line_address(input int line);
            if (line < 6) begin
                return BASE + 32'((line % 3) * SET_STRIDE + (line / 3) * 16);
            end
            return BASE + 32'(ISOLATED_BASE) + 32'((line - 6) * 16);
        endfunction

        function automatic logic [31:0] initial_word(input logic [31:0] a);
            return (a & 32'hffff_fffc) ^ 32'hcafe_1234;
        endfunction

        beat_t memory[logic [31:3]];
        logic [31:0] golden[logic [31:2]];
        int memory_age = 0;
        int latency = 0;
        bit random_latency = 0;
        bit reject_writes = 0;
        bit reject_reads = 0;
        int rejected_write_half = -1; // -1 rejects both beats; 0/1 selects low/high.
        logic [31:0] rejected_line;
        logic [31:0] rejected_read_beat;
        int memory_reads = 0;
        int memory_writes = 0;
        int failed_writes = 0;
        int failed_reads = 0;
        int completed[MAX_TILES];
        int faults[MAX_TILES];
        int reports[MAX_TILES];
        int withdrawals[MAX_TILES];
        int consecutive_withdrawals[MAX_TILES];
        bit grant_waiting_access[MAX_TILES];
        bit previous_report[MAX_TILES];
        bit expected_loss[MAX_TILES];
        logic [31:0] expected_loss_line[MAX_TILES];
        bit expect_fault[MAX_TILES];
        int transactions[8];
        int beats[8];
        int flushes = 0;
        int transfers = 0;
        int fetches = 0;
        int cleaning_snoops = 0;
        int halted_snoops = 0;
        logic [MAX_TILES-1:0] fetch_completed;
        int total_completed = 0;
        int trial_start_transactions[8];
        int trial_start_beats[8];
        int trial_start_reads;
        int trial_start_writes;
        int trial_start_completed;
        int trial_start_withdrawals;
        int trial_count = 0;
        bus_phase_t previous_bus_state = IDLE;
        bit strict_withdrawals = 0;
        string trial = "initialization";

        // Hart model for atomics. A hart raises lock with its address, enables
        // locked accesses only once lock_wait falls, and after the locked write
        // holds lock until lock_wait rises (dcache_if.vh). LR reserves a word;
        // the hart's SC, or snooped naming the word's line, ends the reservation.
        // LOCK_CYCLES bounds each wait at this fixture's memory latencies.
        localparam int LOCK_CYCLES = 2000;
        localparam int LOCK_WINDOW = 64; // Cycles a peer holds a lock that blocks this hart's store.
        bit awaiting_service[MAX_TILES]; // A retired store to service_line still needs the fabric.
        logic [31:0] service_line[MAX_TILES];
        bit reserved[MAX_TILES];
        logic [31:0] reserved_address[MAX_TILES]; // Meaningful with reserved.
        logic [31:0] loaded[MAX_TILES]; // read_data of the hart's last completed load.
        logic [31:0] atomic_old[MAX_TILES]; // Load result of the hart's last AMO.

        function automatic beat_t memory_at(input logic [31:0] a);
            if (memory.exists(a[31:3]) != 0) begin
                return memory[a[31:3]];
            end
            return {initial_word(a + 32'd4), initial_word(a)};
        endfunction

        function automatic logic [31:0] golden_word(input logic [31:0] a);
            if (golden.exists(a[31:2]) != 0) begin
                return golden[a[31:2]];
            end
            return initial_word(a);
        endfunction

        function automatic logic [127:0] golden_line(input logic [31:0] a);
            logic [31:0] base_address;
            base_address = a & 32'hffff_fff0;
            return {golden_word(base_address + 32'd12), golden_word(base_address + 32'd8),
                golden_word(base_address + 32'd4), golden_word(base_address)};
        endfunction

        function automatic logic [31:0] expected_load(input int tile,
            input logic [31:0] a,
            input access_size_t access_size);
            logic [31:0] word_data;
            word_data = golden_word(a);
            // Overlay this hart's completed, private stores in program order.
            // Other harts see each store only when its cache acquires ownership
            // and merges it, independently of the store's earlier completion.
            for (int slot = 0; slot < private_count[tile]; slot++) begin
                if (private_stores[tile][slot].address[31:2] == a[31:2]) begin
                    logic [31:0] mask;
                    mask = private_stores[tile][slot].size == ACCESS_BYTE ? 32'hff :
                        (private_stores[tile][slot].size == ACCESS_HALF ? 32'hffff : '1);
                    mask <<= 8 * private_stores[tile][slot].address[1:0];
                    word_data = (word_data & ~mask) |
                        ((private_stores[tile][slot].data << (8 * private_stores[tile][slot].address[1:0])) & mask);
                end
            end
            word_data >>= 8 * a[1:0];
            case (access_size)
                ACCESS_BYTE: begin
                    return word_data & 32'hff;
                end

                ACCESS_HALF: begin
                    return word_data & 32'hffff;
                end

                default: begin
                    return word_data;
                end
            endcase
        endfunction

        function automatic cache_state_t resident_state(input int tile,
            input logic [31:0] a);
            daddr_t fields;
            fields = daddr_t'(a);
            for (int way = 0; way < 2; way++) begin
                if (frame_state[tile][fields.idx][way] != INVALID && frame_tag[tile][fields.idx][way] == fields.tag) begin
                    return frame_state[tile][fields.idx][way];
                end
            end
            return INVALID;
        endfunction

        function automatic string tile_bits(input logic [MAX_TILES-1:0] bits);
            if (num_tiles == 2) begin
                return $sformatf("%b", bits[1:0]);
            end
            return $sformatf("%b", bits);
        endfunction

        task automatic check(input bit condition,
            input string message);
            assert (condition)
            else begin
                $fatal(1, "environment=%0d protocols=%s trial=%s t=%0t tiles=%0d source=%0d bus=%s owner=%0d: %s",
                    environment_index, protocols, trial, $time, num_tiles, clean_line_source,
                    bus_state.name(), bus_owner, message);
            end
        endtask

        always_comb begin
            coherence.model_ram.read_data = memory_at(coherence.model_ram.address);
        end
        assign coherence.model_ram.complete = coherence.model_ram.valid &&
            memory_age >= latency;
        assign coherence.model_ram.error = coherence.model_ram.complete &&
            ((coherence.model_ram.operation == MEMORY_WRITE && reject_writes &&
              coherence.model_ram.address[31:4] == rejected_line[31:4] &&
              (rejected_write_half < 0 || int'(coherence.model_ram.address[3]) == rejected_write_half)) ||
             (coherence.model_ram.operation != MEMORY_WRITE && reject_reads &&
              coherence.model_ram.address == rejected_read_beat));

        always @(posedge clk) begin
            if (!n_rst || !coherence.model_ram.valid || coherence.model_ram.complete) begin
                memory_age <= 0;
            end
            else begin
                memory_age <= memory_age + 1;
            end
            if (n_rst && coherence.model_ram.complete) begin
                if (random_latency) begin
                    latency <= $urandom_range(0, 5);
                end
                if ((coherence.model_ram.valid && coherence.model_ram.operation != MEMORY_WRITE)) begin
                    memory_reads++;
                    if (coherence.model_ram.error) begin
                        failed_reads++;
                    end
                end
                if ((coherence.model_ram.valid && coherence.model_ram.operation == MEMORY_WRITE)) begin
                    beat_t merged;
                    memory_writes++;
                    if (coherence.model_ram.error) begin
                        failed_writes++;
                    end
                    else begin
                        merged = memory_at(coherence.model_ram.address);
                        for (int lane = 0; lane < 8; lane++) begin
                            if (coherence.model_ram.byte_enable[lane]) begin
                                merged[8*lane +: 8] = coherence.model_ram.write_data[8*lane +: 8];
                            end
                        end
                        memory[coherence.model_ram.address[31:3]] = merged;
                    end
                end
            end
        end

        // The model keeps completed queued stores private to their hart until a
        // drain merges them. A loss report restores the beats memory accepted.
        always @(posedge clk) begin
            if (!n_rst) begin
                previous_bus_state = IDLE;
                fetch_completed = '0;
                for (int tile = 0; tile < num_tiles; tile++) begin
                    grant_waiting_access[tile] = 0;
                    previous_report[tile] = 0;
                    expected_loss[tile] = 0;
                    expected_loss_line[tile] = '0;
                    private_count[tile] = 0;
                    consecutive_withdrawals[tile] = 0;
                end
            end
            else begin
                fetch_completed = '0;
                for (int tile = 0; tile < num_tiles; tile++) begin
                    fetch_completed[tile] = fetching[tile] && !fetch_wait[tile];
                end
                if (previous_bus_state == IDLE && bus_state != IDLE) begin
                    if (bus_state == FETCH) begin
                        fetches++;
                    end
                    else begin
                        transactions[int'(request[int'(bus_owner)])]++;
                    end
                end
                previous_bus_state = bus_state;
                if (bus_state == FLUSH_LOW && coherence.model_ram.complete) begin
                    flushes++;
                end
                if (bus_state == TRANSFER_LOW) begin
                    transfers++;
                end
                // Ownership makes merged stores visible in the reference memory.
                // Update every hart's visible writes before comparing loads.
                for (int tile = 0; tile < num_tiles; tile++) begin
                    if (visible_store[tile]) begin
                        logic [31:0] mask;
                        mask = visible_size[tile] == ACCESS_BYTE ? 32'hff :
                            (visible_size[tile] == ACCESS_HALF ? 32'hffff : '1);
                        mask <<= 8 * visible_address[tile][1:0];
                        golden[visible_address[tile][31:2]] = (golden_word(visible_address[tile]) & ~mask) |
                            ((visible_data[tile] << (8 * visible_address[tile][1:0])) & mask);
                    end
                end
                for (int tile = 0; tile < num_tiles; tile++) begin
                    check(writeback_failed[tile] == expected_loss[tile], "loss report differs from preceding failed transfer");
                    if (writeback_failed[tile]) begin
                        beat_t low_beat;
                        beat_t high_beat;
                        check(!previous_report[tile], "writeback_failed must pulse for one cycle");
                        check(failed_line[tile][3:0] == 0, "loss report must be line aligned");
                        check(failed_line[tile] == expected_loss_line[tile], "loss report names a different transfer");
                        reports[tile]++;
                        low_beat = memory_at(failed_line[tile]);
                        high_beat = memory_at(failed_line[tile] + 32'd8);
                        golden[failed_line[tile][31:2]] = low_beat[31:0];
                        golden[failed_line[tile][31:2] + 30'd1] = low_beat[63:32];
                        golden[failed_line[tile][31:2] + 30'd2] = high_beat[31:0];
                        golden[failed_line[tile][31:2] + 30'd3] = high_beat[63:32];
                        check(resident_state(tile, failed_line[tile]) == INVALID, "lost line remains resident");
                    end
                    previous_report[tile] = writeback_failed[tile];
                    expected_loss[tile] = (request[tile] == BUS_WRITEBACK && !request_wait[tile] && request_error[tile]) ||
                        snoop_command[tile] == SNOOP_WRITE_FAILED || (drain_done[tile] && beat_failed[tile]);
                    if (expected_loss[tile]) begin
                        expected_loss_line[tile] = (snoop_command[tile] == SNOOP_WRITE_FAILED ?
                            snoop_address[tile] : request_address[tile]) & 32'hffff_fff0;
                    end
                    if (snoop_lookup[tile] && grant_waiting_access[tile]) begin
                        check(0, "snoop removes a granted line before the waiting access completes");
                    end
                    if (snoop_lookup[tile] && clean[tile]) begin
                        cleaning_snoops++;
                    end
                    if (snoop_lookup[tile] && halt[tile]) begin
                        halted_snoops++;
                    end
                    if (abort_request[tile]) begin
                        withdrawals[tile]++;
                        consecutive_withdrawals[tile]++;
                        if (strict_withdrawals) begin
                            check(consecutive_withdrawals[tile] <= 1, "same ping-pong access withdrawn twice before completion");
                        end
                        if ($test$plusargs("trace")) begin
                            $display("WITHDRAW trial=%s t=%0t tile=%0d request=%s address=%08x",
                                trial, $time, tile, request[tile].name(), request_address[tile]);
                        end
                    end
                    if (!request_wait[tile] && request[tile] != BUS_IDLE) begin
                        beats[int'(request[tile])]++;
                        if (request[tile] == BUS_UPGRADE ||
                            (request[tile] inside {BUS_READ, BUS_READ_EXCLUSIVE} && request_address[tile][3])) begin
                            grant_waiting_access[tile] = !request_error[tile] && !draining[tile] &&
                                (depth == 0 || request[tile] != BUS_UPGRADE);
                        end
                    end
                    if (queue_pop[tile]) begin
                        check(private_count[tile] > 0, "reference queue underflow");
                        if (!beat_failed[tile]) begin
                            check(visible_store[tile] && visible_address[tile] == private_stores[tile][0].address &&
                                visible_data[tile] == private_stores[tile][0].data &&
                                visible_size[tile] == private_stores[tile][0].size, "drain differs from oldest completed store");
                        end
                        for (int slot = 0; slot < 3; slot++) begin
                            private_stores[tile][slot] = private_stores[tile][slot + 1];
                        end
                        private_count[tile]--;
                    end
                    if (fault[tile]) begin
                        check(expect_fault[tile], $sformatf("unexpected access fault tile=%0d address=%08x", tile, address[tile]));
                        check(!hit[tile], "fault and hit coincide");
                        faults[tile]++;
                        completed[tile]++;
                        total_completed++;
                        grant_waiting_access[tile] = 0;
                        consecutive_withdrawals[tile] = 0;
                    end
                    if (hit[tile]) begin
                        check(!expect_fault[tile], "access succeeds when an error is expected");
                        if (queue_push[tile]) begin
                            check(private_count[tile] < depth, "reference queue overflow");
                            private_stores[tile][private_count[tile]] = '{address: address[tile],
                                data: write_data[tile], size: size[tile]};
                            private_count[tile]++;
                        end
                        if (reading[tile]) begin
                            if (forwarding[tile]) begin
                                for (int peer = 0; peer < num_tiles; peer++) begin
                                    forwarding_peer_writes += int'(peer != tile &&
                                        resident_state(peer, address[tile]) == MODIFIED);
                                end
                            end
                            check(read_data[tile] === expected_load(tile, address[tile], size[tile]),
                                $sformatf("load tile=%0d address=%08x size=%s got=%08x expected=%08x", tile,
                                    address[tile], size[tile].name(), read_data[tile], expected_load(tile, address[tile], size[tile])));
                        end
                        completed[tile]++;
                        total_completed++;
                        grant_waiting_access[tile] = 0;
                        consecutive_withdrawals[tile] = 0;
                    end
                end
                if ($test$plusargs("trace") && bus_state != IDLE) begin
                    $display("COHERENCE trial=%s t=%0t bus=%s owner=%0d request=%s a=%08x mem=%b%b response=%s hit=%s fault=%s",
                        trial, $time, bus_state.name(), bus_owner, request[int'(bus_owner)].name(),
                        coherence.model_ram.address, (coherence.model_ram.valid && coherence.model_ram.operation != MEMORY_WRITE), (coherence.model_ram.valid && coherence.model_ram.operation == MEMORY_WRITE), coherence.model_ram.complete, tile_bits(hit), tile_bits(fault));
                end
            end
        end

        // This scan covers every frame on every clock, so it formats a message only
        // for a failed check. An unknown comparison fails too.
        always @(negedge clk) begin
            #2;
            if (n_rst) begin
                for (int tile = 0; tile < num_tiles; tile++) begin
                    for (int set_index = 0; set_index < NUM_SETS; set_index++) begin
                        for (int way = 0; way < 2; way++) begin
                            logic [31:0] line;
                            cache_state_t state_value;
                            line = {frame_tag[tile][set_index][way], DIDX_W'(set_index), 4'b0};
                            state_value = frame_state[tile][set_index][way];
                            if (cache_protocol[tile] == MSI) begin
                                if ((state_value != EXCLUSIVE) !== 1'b1) begin
                                    check(0, $sformatf("MSI tile=%0d holds EXCLUSIVE", tile));
                                end
                            end
                            if (state_value inside {EXCLUSIVE, MODIFIED}) begin
                                for (int peer = 0; peer < num_tiles; peer++) begin
                                    if (peer != tile && (resident_state(peer, line) == INVALID) !== 1'b1) begin
                                        check(0,
                                            $sformatf("sole ownership line=%08x tile=%0d state=%s peer=%0d holds=%s",
                                                line, tile, state_value.name(), peer, $sformatf("%0d", resident_state(peer, line))));
                                    end
                                end
                            end
                            if (state_value inside {SHARED, EXCLUSIVE} && !partial_fill[tile][set_index][way] &&
                                    frame_data[tile][set_index][way] !== golden_line(line)) begin
                                check(0,
                                    $sformatf("stale clean line=%08x tile=%0d state=%s data=%032x golden=%032x",
                                        line, tile, state_value.name(), frame_data[tile][set_index][way], golden_line(line)));
                            end
                        end
                    end
                end
            end
        end

        always @(posedge clk) begin
            if (n_rst) begin
                for (int tile = 0; tile < num_tiles; tile++) begin
                    if (hit[tile] && reading[tile]) begin
                        loaded[tile] = read_data[tile];
                    end
                    if (snooped[tile] &&
                            (snooped_address[tile] & 32'hffff_fff0) == (reserved_address[tile] & 32'hffff_fff0)) begin
                        reserved[tile] = 0;
                    end

                    // An ownership grant or a refill's high beat for the line
                    // serves the store. A cache locks only with no queued store
                    // waiting for the bus (coherent_bus_if.vh), so no lock of
                    // this hart takes effect before then.
                    if (awaiting_service[tile] && !request_wait[tile] && !request_error[tile] &&
                            request_address[tile][31:4] == service_line[tile][31:4] &&
                            (line_request[tile] == COHERENT_UPGRADE ||
                            (line_request[tile] inside {COHERENT_READ, COHERENT_READ_EXCLUSIVE} &&
                            request_address[tile][3]))) begin
                        awaiting_service[tile] = 0;
                    end
                    if (awaiting_service[tile]) begin
                        check(!(locking[tile] && !lock_wait[tile]),
                            $sformatf("tile=%0d lock takes effect while its retired store to line %08x still needs the fabric",
                                tile, service_line[tile] & 32'hffff_fff0));
                    end
                end
                // A lock is in effect from lock_wait falling until it rises
                // again; two on one line would let their atomics interleave.
                for (int first = 0; first < num_tiles; first++) begin
                    for (int second = first + 1; second < num_tiles; second++) begin
                        if (locking[first] && !lock_wait[first] && locking[second] && !lock_wait[second]) begin
                            check(address[first][31:4] != address[second][31:4],
                                $sformatf("tiles %0d and %0d hold locks on line %08x together", first, second,
                                    address[first] & 32'hffff_fff0));
                        end
                    end
                end
            end
        end

        task automatic begin_trial(input string name);
            trial = name;
            for (int kind = 0; kind < 8; kind++) begin
                trial_start_transactions[kind] = transactions[kind];
                trial_start_beats[kind] = beats[kind];
            end
            trial_start_reads = memory_reads;
            trial_start_writes = memory_writes;
            trial_start_completed = total_completed;
            trial_start_withdrawals = 0;
            for (int tile = 0; tile < num_tiles; tile++) begin
                trial_start_withdrawals += withdrawals[tile];
            end
        endtask

        task automatic end_trial;
            int withdrawn;
            withdrawn = 0;
            for (int tile = 0; tile < num_tiles; tile++) begin
                withdrawn += withdrawals[tile];
            end
            trial_count++;
            $display("PASS pair environment=%0d protocols=%s trial=%s accesses=%0d read=%0d read_exclusive=%0d upgrades=%0d writebacks=%0d mem_reads=%0d mem_writes=%0d withdrawals=%0d",
                environment_index, protocols, trial, total_completed - trial_start_completed, transactions[int'(BUS_READ)] - trial_start_transactions[int'(BUS_READ)],
                transactions[int'(BUS_READ_EXCLUSIVE)] - trial_start_transactions[int'(BUS_READ_EXCLUSIVE)],
                transactions[int'(BUS_UPGRADE)] - trial_start_transactions[int'(BUS_UPGRADE)],
                transactions[int'(BUS_WRITEBACK)] - trial_start_transactions[int'(BUS_WRITEBACK)],
                memory_reads - trial_start_reads, memory_writes - trial_start_writes, withdrawn - trial_start_withdrawals);
        endtask

        task automatic reset_environment;
            @(negedge clk);
            n_rst = 0;
            probe = '0;
            reading = '0;
            writing = '0;
            halt = '0;
            clean = '0;
            locking = '0;
            fetching = '0;
            reject_writes = 0;
            reject_reads = 0;
            rejected_write_half = -1;
            random_latency = 0;
            strict_withdrawals = 0;
            latency = 0;
            memory.delete();
            golden.delete();
            for (int tile = 0; tile < num_tiles; tile++) begin
                address[tile] = BASE;
                probe_address[tile] = BASE;
                write_data[tile] = '0;
                size[tile] = ACCESS_WORD;
                probe_size[tile] = ACCESS_WORD;
                expect_fault[tile] = 0;
                reserved[tile] = 0;
                awaiting_service[tile] = 0;
            end
            repeat (3) begin
                @(negedge clk);
            end
            n_rst = 1;
            @(negedge clk);
        endtask

        task automatic prepare_access(input int tile,
            input logic [31:0] a,
            input bit store,
            input logic [31:0] data = '0,
            input access_size_t access_size = ACCESS_WORD,
            input bit failing = 0);
            address[tile] = a;
            write_data[tile] = data;
            size[tile] = access_size;
            probe_address[tile] = a;
            probe_size[tile] = access_size;
            probe[tile] = 1;
            expect_fault[tile] = failing;
        endtask

        task automatic activate_access(input int tile,
            input bit store);
            probe[tile] = 0;
            writing[tile] = store;
            reading[tile] = !store;
        endtask

        task automatic finish_access(input int tile,
            input int before_count);
            int cycles;
            cycles = 0;
            while (completed[tile] == before_count) begin
                @(negedge clk);
                cycles++;
                check(cycles < 1000, $sformatf("access timeout tile=%0d controller=%s", tile, controller[tile].name()));
            end
            check(completed[tile] == before_count + 1, "access completes more than once");
            reading[tile] = 0;
            writing[tile] = 0;
            expect_fault[tile] = 0;
        endtask

        task automatic access(input int tile,
            input logic [31:0] a,
            input bit store = 0,
            input logic [31:0] data = '0,
            input access_size_t access_size = ACCESS_WORD,
            input bit failing = 0);
            int before_count;
            before_count = completed[tile];
            prepare_access(tile, a, store, data, access_size, failing);
            @(negedge clk);
            activate_access(tile, store);
            finish_access(tile, before_count);
        endtask

        task automatic maintain(input int tile,
            input bit terminal = 0);
            int cycles;
            clean[tile] = !terminal;
            halt[tile] = terminal;
            cycles = 0;
            while (!(terminal ? flushed[tile] : clean_done[tile])) begin
                @(negedge clk);
                cycles++;
                check(cycles < 1000 + SCAN_EDGES, "maintenance timeout");
            end
            if (!terminal) begin
                clean[tile] = 0;
                repeat (2) begin
                    @(negedge clk);
                end
            end
        endtask

        task automatic expect_state(input int tile,
            input logic [31:0] a,
            input cache_state_t value);
            check(resident_state(tile, a) == value,
                $sformatf("line=%08x tile=%0d state=%s expected=%s", a, tile, $sformatf("%0d", resident_state(tile, a)), value.name()));
        endtask

        task automatic expect_traffic(input int reads,
            input int exclusive_reads,
            input int upgrades,
            input int writebacks,
            input int mem_reads,
            input int mem_writes);
            check(transactions[int'(BUS_READ)] - trial_start_transactions[int'(BUS_READ)] == reads, "BUS_READ count");
            check(transactions[int'(BUS_READ_EXCLUSIVE)] - trial_start_transactions[int'(BUS_READ_EXCLUSIVE)] == exclusive_reads,
                "BUS_READ_EXCLUSIVE count");
            check(transactions[int'(BUS_UPGRADE)] - trial_start_transactions[int'(BUS_UPGRADE)] == upgrades, "BUS_UPGRADE count");
            check(transactions[int'(BUS_WRITEBACK)] - trial_start_transactions[int'(BUS_WRITEBACK)] == writebacks, "BUS_WRITEBACK count");
            check(memory_reads - trial_start_reads == mem_reads, "memory read beat count");
            check(memory_writes - trial_start_writes == mem_writes, "memory write beat count");
            check(transactions[int'(BUS_UNCACHED_READ)] == trial_start_transactions[int'(BUS_UNCACHED_READ)] &&
                transactions[int'(BUS_UNCACHED_WRITE)] == trial_start_transactions[int'(BUS_UNCACHED_WRITE)], "unexpected uncached traffic");
            check(beats[int'(BUS_READ)] - trial_start_beats[int'(BUS_READ)] == reads * 2, "read completion count");
            check(beats[int'(BUS_READ_EXCLUSIVE)] - trial_start_beats[int'(BUS_READ_EXCLUSIVE)] == exclusive_reads * 2,
                "read-exclusive completion count");
            check(beats[int'(BUS_UPGRADE)] - trial_start_beats[int'(BUS_UPGRADE)] == upgrades, "upgrade completion count");
            check(beats[int'(BUS_WRITEBACK)] - trial_start_beats[int'(BUS_WRITEBACK)] == writebacks * 2, "writeback completion count");
        endtask

        task automatic transitions;
            logic [31:0] a;
            logic [31:0] b;
            a = line_address(6);
            b = line_address(7);
            reset_environment();
            begin_trial("lone_reader_clean_state");
            access(0, a);
            expect_state(0, a, clean_owned_state(0));
            expect_traffic(1, 0, 0, 0, 2, 0);
            end_trial();
            begin_trial("second_reader_shares_clean_line");
            access(1, a);
            expect_state(0, a, SHARED);
            expect_state(1, a, SHARED);
            expect_traffic(1, 0, 0, 0, clean_line_source ? 0 : 2, 0);
            end_trial();
            if (num_tiles == 3) begin
                access(2, a);
                expect_state(2, a, SHARED);
            end
            access(0, b);
            begin_trial("lone_reader_store_ownership");
            access(0, b, 1, 32'h1122_3344);
            expect_state(0, b, MODIFIED);
            expect_traffic(0, 0, int'(cache_protocol[0] == MSI), 0, 0, 0);
            end_trial();
            if (cache_protocol[0] == MSI) begin
                begin_trial("MSI_writeback_leaves_SHARED");
                maintain(0);
                expect_state(0, b, SHARED);
                expect_traffic(0, 0, 0, 1, 0, 2);
                end_trial();
                begin_trial("MSI_store_after_writeback_upgrades_once");
                access(0, b, 1, 32'h1122_3344);
                expect_state(0, b, MODIFIED);
                expect_traffic(0, 0, 1, 0, 0, 0);
                end_trial();
            end
            begin_trial("S_to_M_upgrade_and_S_to_I");
            access(0, a, 1, 32'h5566_7788);
            expect_state(0, a, MODIFIED);
            expect_state(1, a, INVALID);
            if (num_tiles == 3) begin
                expect_state(2, a, INVALID);
            end
            expect_traffic(0, 0, 1, 0, 0, 0);
            end_trial();
            begin_trial("M_to_S_dirty_peer_read");
            access(1, a);
            expect_state(0, a, SHARED);
            expect_state(1, a, SHARED);
            expect_traffic(1, 0, 0, 0, 0, 2);
            end_trial();
            access(0, a, 1, 32'h99aa_bbcc);
            begin_trial("M_to_I_and_I_to_M_peer_store");
            access(1, a, 1, 32'hdead_beef);
            expect_state(0, a, INVALID);
            expect_state(1, a, MODIFIED);
            expect_traffic(0, 1, 0, 0, 0, 2);
            end_trial();
            begin_trial("writeback_leaves_clean_owned_state");
            maintain(1);
            expect_state(1, a, clean_owned_state(1));
            expect_traffic(0, 0, 0, 1, 0, 2);
            end_trial();
            begin_trial("clean_owner_invalidated_by_peer_store");
            access(0, a, 1, 32'h7654_3210);
            expect_state(1, a, INVALID);
            expect_state(0, a, MODIFIED);
            expect_traffic(0, 1, 0, 0, clean_line_source ? 0 : 2, 0);
            end_trial();
            begin_trial("I_to_M_store_miss_all_peers_absent");
            access(1, line_address(8), 1, 32'h1020_3040);
            expect_state(1, line_address(8), MODIFIED);
            expect_traffic(0, 1, 0, 0, 2, 0);
            end_trial();
        endtask

        task automatic simultaneous_stores;
            int before0;
            int before1;
            int before_abort;
            logic [31:0] a;
            a = line_address(6);
            reset_environment();
            access(0, a);
            access(1, a);
            strict_withdrawals = 1;
            begin_trial("simultaneous_shared_stores_and_ping_pong");
            before_abort = withdrawals[0] + withdrawals[1];
            for (int iteration = 0; iteration < 16; iteration++) begin
                // Both caches start each collision SHARED, and write distinct words.
                access(0, a);
                access(1, a);
                before0 = completed[0];
                before1 = completed[1];
                prepare_access(0, a, 1, 32'h1000_0000 + 32'(iteration));
                prepare_access(1, a + 32'd4, 1, 32'h2000_0000 + 32'(iteration));
                @(negedge clk);
                activate_access(0, 1);
                activate_access(1, 1);
                while (completed[0] == before0 || completed[1] == before1) begin
                    @(negedge clk);
                    if (completed[0] != before0) begin
                        reading[0] = 0;
                        writing[0] = 0;
                    end
                    if (completed[1] != before1) begin
                        reading[1] = 0;
                        writing[1] = 0;
                    end
                end
                access(0, a);
                access(1, a + 32'd4);
            end
            check(withdrawals[0] + withdrawals[1] > before_abort, "simultaneous stores never withdraw an upgrade");
            check(transactions[int'(BUS_UPGRADE)] - trial_start_transactions[int'(BUS_UPGRADE)] == 16,
                "one winning upgrade per shared-store collision");
            check(transactions[int'(BUS_READ_EXCLUSIVE)] - trial_start_transactions[int'(BUS_READ_EXCLUSIVE)] == 16,
                "one losing upgrade becomes read-exclusive per collision");
            strict_withdrawals = 0;
            end_trial();
        endtask

        task automatic victim_race;
            logic [31:0] a;
            int before0;
            int before1;
            int before_abort;
            int before_writes;
            a = line_address(0);
            reset_environment();
            access(0, a, 1, 32'haaaa_0001);
            access(0, line_address(1));
            // Serving tile zero last makes tile one's simultaneous miss win.
            access(0, line_address(1));
            begin_trial("victim_writeback_withdrawn_by_peer_read_exclusive");
            before0 = completed[0];
            before1 = completed[1];
            before_abort = withdrawals[0];
            before_writes = memory_writes;
            prepare_access(0, line_address(2), 0);
            prepare_access(1, a, 1, 32'hbbbb_0002);
            @(negedge clk);
            activate_access(0, 0);
            activate_access(1, 1);
            while (completed[0] == before0 || completed[1] == before1) begin
                @(negedge clk);
                if (completed[0] != before0) begin
                    reading[0] = 0;
                end
                if (completed[1] != before1) begin
                    writing[1] = 0;
                end
            end
            check(withdrawals[0] == before_abort + 1, "victim writeback not withdrawn");
            check(transactions[int'(BUS_WRITEBACK)] == trial_start_transactions[int'(BUS_WRITEBACK)], "withdrawn victim writeback reaches bus");
            check(memory_writes == before_writes + 2, "victim flush must write exactly two beats");
            maintain(1);
            check(32'(memory_at(a)) == 32'hbbbb_0002, "memory loses newer peer store after withdrawn writeback");
            end_trial();
        endtask

        // Activate the peer first, then place a probe or held access on the exact
        // lookup edge. The peer's transaction supplies the snoop.
        // Mode 0: idle probe on a clean line's invalidation edge.
        // Mode 1: held load hit on the invalidation edge.
        // Mode 2: held store hit to another word on the invalidation edge.
        // Mode 3: held store hit on a peer load's read-snoop edge.
        // Mode 4: idle probe on the read-snoop edge of a MODIFIED line whose four
        // words all differ from memory; the probe holds the read port on the
        // lookup edge, and the peer's copy must still carry the supplied low half.
        // Mode 5 repeats the idle probe on three edges after the dirty lookup, delaying the low-half read.
        task automatic snoop_edge_races;
            logic [31:0] a;
            int before0;
            int before1;
            int overlaps_before;
            a = line_address(6);
            for (int mode = 0; mode < 6; mode++) begin
                reset_environment();
                if (mode >= 4) begin
                    for (int word = 0; word < 4; word++) begin
                        access(0, a + 32'(4 * word), 1, 32'h5a00_0000 + 32'(word));
                    end
                    expect_state(0, a, MODIFIED);
                end
                else begin
                    access(0, a);
                end
                begin_trial(mode == 0 ? "probe_captured_on_invalidation_edge" :
                    (mode == 1 ? "held_load_hit_invalidated_before_completion" :
                    (mode == 2 ? "store_hit_on_invalidate_edge" :
                    (mode == 3 ? "store_hit_on_read_snoop_edge" :
                    (mode == 4 ? "probe_captured_on_dirty_read_supply_edge" :
                    "probes_repeated_across_dirty_read_supply")))));
                before0 = completed[0];
                before1 = completed[1];
                overlaps_before = supply_probe_overlaps;
                if (mode != 0 && mode < 4) begin
                    prepare_access(0, a, mode >= 2, 32'h1234_5678);
                    @(negedge clk);
                    probe[0] = 0;
                end
                prepare_access(1, mode == 2 ? a + 32'd4 : a, mode < 3, 32'h8765_4321);
                @(negedge clk);
                activate_access(1, mode < 3);
                while (snoop_command[0] != (mode >= 3 ? SNOOP_READ : SNOOP_INVALIDATE)) begin
                    @(negedge clk);
                end
                if (mode == 0 || mode >= 4) begin
                    prepare_access(0, a, 0);
                end
                else begin
                    activate_access(0, mode >= 2);
                end
                #2;
                check(!hit[0], "snoop lookup allows stale held hit to complete");
                @(negedge clk);
                if (mode == 5) begin
                    repeat (3) begin
                        @(posedge clk);
                        check(snoop_request[0] && !snoop_lookup[0] && probe_taken[0],
                            "expected a hart probe while the dirty read-snoop command is held after lookup");
                        @(negedge clk);
                    end
                end
                if (mode == 0 || mode >= 4) begin
                    activate_access(0, 0);
                end
                if (mode >= 4) begin
                    check(supply_probe_overlaps == overlaps_before + 1,
                        "probe does not take the read port on the dirty supply's lookup edge");
                end
                while (completed[0] == before0 || completed[1] == before1) begin
                    @(negedge clk);
                    if (completed[0] != before0) begin
                        reading[0] = 0;
                        writing[0] = 0;
                    end
                    if (completed[1] != before1) begin
                        writing[1] = 0;
                        reading[1] = 0;
                    end
                end
                // The scoreboard compares each load with the stored words, and the
                // peer's clean copy with the whole line.
                for (int word = 0; word < (mode >= 4 ? 4 : 1); word++) begin
                    access(1, a + 32'(4 * word));
                end
                end_trial();
            end
        endtask

        task automatic subwords_and_maintenance;
            logic [31:0] a;
            int before0;
            int before_snoops;
            a = line_address(9);
            reset_environment();
            begin_trial("cached_and_uncached_byte_half_word_lanes");
            for (int offset = 0; offset < 8; offset++) begin
                access(0, a + 32'(offset), 1, 32'h80 + 32'(offset), ACCESS_BYTE);
                access(1, a + 32'(offset), 0, '0, ACCESS_BYTE);
                access(1, IO_BASE + 32'(offset), 1, 32'h40 + 32'(offset), ACCESS_BYTE);
                access(0, IO_BASE + 32'(offset), 0, '0, ACCESS_BYTE);
            end
            for (int offset = 0; offset < 8; offset += 2) begin
                access(1, a + 32'(offset), 1, 32'hba00 + 32'(offset), ACCESS_HALF);
                access(0, a + 32'(offset), 0, '0, ACCESS_HALF);
                access(0, IO_BASE + 32'(offset), 1, 32'hca00 + 32'(offset), ACCESS_HALF);
                access(1, IO_BASE + 32'(offset), 0, '0, ACCESS_HALF);
            end
            end_trial();
            access(0, a, 1, 32'h0102_0304);
            begin_trial("cleaning_cache_answers_peer_snoop");
            before0 = reports[0];
            before_snoops = cleaning_snoops;
            clean[0] = 1;
            access(1, a);
            while (!clean_done[0]) begin
                @(negedge clk);
            end
            check(reports[0] == before0, "successful clean reports a loss");
            check(cleaning_snoops > before_snoops, "peer never snoops the cleaning cache");
            clean[0] = 0;
            repeat (2) begin
                @(negedge clk);
            end
            end_trial();
            access(0, a, 1, 32'h0a0b_0c0d);
            maintain(0, 1);
            begin_trial("halted_cache_answers_reads_and_invalidations");
            before_snoops = halted_snoops;
            access(1, a);
            expect_state(0, a, SHARED);
            access(1, a, 1, 32'h0506_0708);
            expect_state(0, a, INVALID);
            check(flushed[0], "halted flush completion loses sticky state");
            check(halted_snoops == before_snoops + 2, "halted cache must answer both read and invalidation");
            end_trial();
        endtask

        task automatic error_trials;
            logic [31:0] a;
            int reports_before;
            int faults_before;
            a = line_address(12);
            reset_environment();
            begin_trial("read_only_line_dirty_flush_failure");
            access(0, a, 1, 32'hfeed_face);
            reports_before = reports[0];
            reject_writes = 1;
            rejected_line = a;
            access(1, a);
            check(reports[0] == reports_before + 1, "supplier loss report count");
            check(failed_line[0] == a, "supplier loss address");
            expect_state(0, a, INVALID);
            expect_state(1, a, clean_owned_state(1));
            check(golden_word(a) == initial_word(a), "failed flush changes backing contents");
            end_trial();
            for (int high = 0; high < 2; high++) begin
                reset_environment();
                begin_trial($sformatf("failed_fill_beat_%0d", high));
                reject_reads = 1;
                rejected_read_beat = a + 32'(high * 8);
                faults_before = faults[0];
                reports_before = reports[0];
                access(0, a, 0, '0, ACCESS_WORD, 1);
                check(faults[0] == faults_before + 1, "failed fill fault count");
                check(reports[0] == reports_before, "demand fill generates writeback report");
                expect_state(0, a, INVALID);
                reject_reads = 0;
                access(0, a);
                end_trial();
            end
            for (int high = 0; high < 2; high++) begin
                reset_environment();
                begin_trial($sformatf("failed_store_fill_beat_%0d", high));
                reject_reads = 1;
                rejected_read_beat = a + 32'(high * 8);
                reports_before = reports[0];
                access(0, a, 1, 32'hbad0_0001, ACCESS_WORD, 1);
                expect_state(0, a, INVALID);
                check(reports[0] == reports_before, "failed store refill reports a committed loss");
                reject_reads = 0;
                access(0, a);
                end_trial();
            end
            for (int high = 0; high < 2; high++) begin
                reset_environment();
                begin_trial($sformatf("failed_plain_writeback_beat_%0d", high));
                access(0, a, 1, 32'hace0_1357);
                access(0, a + 32'd8, 1, 32'h1357_ace0);
                reject_writes = 1;
                rejected_line = a;
                rejected_write_half = high;
                reports_before = reports[0];
                maintain(0);
                check(reports[0] == reports_before + 1 && failed_line[0] == a, "plain writeback loss report");
                expect_state(0, a, INVALID);
                end_trial();
            end
            for (int high = 0; high < 2; high++) begin
                reset_environment();
                access(0, a, 1, 32'hface_0001);
                access(0, a + 32'(SET_STRIDE));
                begin_trial($sformatf("failed_demand_victim_writeback_beat_%0d", high));
                reject_writes = 1;
                rejected_line = a;
                rejected_write_half = high;
                reports_before = reports[0];
                access(0, a + 32'(2 * SET_STRIDE));
                check(reports[0] == reports_before + 1 && failed_line[0] == a, "demand victim loss report");
                expect_state(0, a, INVALID);
                expect_state(0, a + 32'(2 * SET_STRIDE), clean_owned_state(0));
                end_trial();
            end
            reset_environment();
            begin_trial("dirty_flush_high_error_faults_reader_and_drops_supplier");
            access(0, a, 1, 32'h5544_3322);
            access(0, a + 32'd8, 1, 32'h9988_7766);
            reject_writes = 1;
            rejected_line = a;
            rejected_write_half = 1;
            reports_before = reports[0];
            faults_before = faults[1];
            access(1, a, 0, '0, ACCESS_WORD, 1);
            // The supplier registers the failure notice before reporting it.
            repeat (2) begin
                @(negedge clk);
            end
            check(reports[0] == reports_before + 1 && failed_line[0] == a, "high flush loss report");
            check(faults[1] == faults_before + 1, "high flush requester fault");
            expect_state(0, a, INVALID);
            expect_state(1, a, INVALID);
            reject_writes = 0;
            access(1, a);
            end_trial();
            reset_environment();
            begin_trial("failed_uncached_read_and_write");
            reject_reads = 1;
            rejected_read_beat = IO_BASE;
            access(0, IO_BASE, 0, '0, ACCESS_WORD, 1);
            reject_reads = 0;
            reject_writes = 1;
            rejected_line = IO_BASE;
            access(1, IO_BASE + 32'd4, 1, 32'habcd_ef01, ACCESS_WORD, 1);
            end_trial();
        endtask

        task automatic drain_all;
            int cycles;
            cycles = 0;
            while (queue_empty != tile_mask ||
                    controller[0] != DCACHE_IDLE || controller[1] != DCACHE_IDLE ||
                    bus_state != IDLE) begin
                @(negedge clk);
                cycles++;
                check(cycles < 2000, "queue drain timeout");
            end
        endtask

        task automatic queued_publication;
            logic [31:0] flag_address;
            logic [31:0] first_payload;
            logic [31:0] second_payload;
            int before0;
            flag_address = line_address(6);
            first_payload = line_address(7);
            second_payload = line_address(8);
            reset_environment();
            access(0, flag_address, 1, 0);
            drain_all();
            expect_state(0, flag_address, MODIFIED);
            begin_trial("owned_flag_publishes_after_uncached_queue_drain");
            before0 = completed[0];
            prepare_access(0, first_payload, 1, 32'h1122_3344);
            @(negedge clk);
            activate_access(0, 1);
            // Capture the next EX probe on each queued store's completion edge.
            probe[0] = 1;
            probe_address[0] = second_payload;
            @(negedge clk);
            check(completed[0] == before0 + 1, "first payload must queue in one edge");
            address[0] = second_payload;
            write_data[0] = 32'h5566_7788;
            probe_address[0] = IO_BASE;
            @(negedge clk);
            check(completed[0] == before0 + 2 && private_count[0] == 2,
                "both payloads must remain queued before the publication barrier");
            expect_state(0, flag_address, MODIFIED);
            probe[0] = 0;
            writing[0] = 0;
            reading[0] = 1;
            address[0] = IO_BASE;
            finish_access(0, before0 + 2);
            check(queue_empty[0] && private_count[0] == 0, "uncached read must drain both payloads");
            expect_state(0, first_payload, MODIFIED);
            expect_state(0, second_payload, MODIFIED);
            check(32'(memory_at(first_payload)) != 32'h1122_3344 &&
                32'(memory_at(second_payload)) != 32'h5566_7788,
                "publication barrier must leave the payloads dirty in the producer");
            access(0, flag_address, 1, 1);
            access(1, flag_address);
            check(read_data[1] == 1, "consumer must observe the published flag");
            access(1, first_payload);
            check(read_data[1] == 32'h1122_3344, "published first payload differs");
            access(1, second_payload);
            check(read_data[1] == 32'h5566_7788, "published second payload differs");
            end_trial();
        endtask

        task automatic queued_trials;
            logic [31:0] a;
            logic [31:0] b;
            logic [31:0] c;
            int before0;
            int before1;
            int before_abort;
            int before_forward;
            int before_snoops;
            int before_reports;
            int cycles;
            a = line_address(0);
            b = line_address(1);
            c = line_address(2);
            reset_environment();
            access(0, a);
            access(1, a);
            begin_trial("queued_shared_head_acquires_ownership");
            access(0, a, 1, 32'h1111_2222);
            check(!queue_empty[0], "shared store must remain private until its drain");
            drain_all();
            expect_state(0, a, MODIFIED);
            expect_state(1, a, INVALID);
            expect_traffic(0, 0, 1, 0, 0, 0);
            access(1, a);
            end_trial();

            reset_environment();
            access(0, a);
            access(1, a);
            begin_trial("upgrade_grant_drains_head_under_continuous_forwarding");
            access(0, a, 1, 32'h3333_4444);
            cycles = 0;
            while (controller[0] != DCACHE_UPGRADE) begin
                @(negedge clk);
                cycles++;
                check(cycles < 100, "queued shared head must request ownership");
            end
            prepare_access(0, a, 0);
            @(negedge clk);
            activate_access(0, 0);
            while (!queue_empty[0]) begin
                @(negedge clk);
                cycles++;
                check(cycles < 100, "upgrade grant must merge the head while loads continue");
            end
            reading[0] = 0;
            expect_state(0, a, MODIFIED);
            access(1, a);
            check(read_data[1] == 32'h3333_4444, "peer must observe the store merged at the grant");
            end_trial();

            reset_environment();
            access(0, a);
            access(1, a);
            begin_trial("private_forwarding_while_peer_writes_same_word");
            before0 = completed[0];
            before1 = completed[1];
            before_forward = forwarding_peer_writes;
            prepare_access(0, a, 1, 32'haaaa_5555);
            prepare_access(1, a, 1, 32'hbbbb_6666);
            @(negedge clk);
            activate_access(0, 1);
            activate_access(1, 1);
            probe[0] = 1;
            while (completed[0] == before0 || completed[1] == before1) begin
                @(negedge clk);
            end
            // The same address/size probe belongs to the following load too.
            // Continuous covered loads keep hart 0's store private as hart 1 drains.
            probe[0] = 0;
            writing = '0;
            reading[0] = 1;
            cycles = 0;
            while (!queue_empty[1] || resident_state(1, a) != MODIFIED) begin
                @(negedge clk);
                cycles++;
                check(cycles < 1000, "peer writer cannot drain");
            end
            repeat (3) begin
                @(negedge clk);
            end
            check(!queue_empty[0] && forwarding_peer_writes > before_forward,
                "covered load must return its queued value while peer owns a newer value");
            reading[0] = 0;
            drain_all();
            access(1, a);
            maintain(0);
            maintain(1);
            check(32'(memory_at(a)) == 32'haaaa_5555, "private store must drain after the peer writer");
            end_trial();

            reset_environment();
            access(0, a, 1, 32'h1234_aaaa);
            drain_all();
            access(0, b);
            begin_trial("aborted_drain_releases_context_for_demand_miss");
            before0 = completed[0];
            before1 = completed[1];
            before_abort = drain_aborts;
            prepare_access(0, c, 1, 32'h5678_bbbb);
            prepare_access(1, a, 1, 32'h9abc_cccc);
            @(negedge clk);
            activate_access(0, 1);
            activate_access(1, 1);
            while (completed[0] == before0 || completed[1] == before1) begin
                @(negedge clk);
            end
            writing = '0;
            cycles = 0;
            while (!abort_request[0]) begin
                @(negedge clk);
                cycles++;
                check(cycles < 1000, "queued victim race must withdraw the drain");
            end
            check(draining[0], "withdrawn request must belong to the queue head");
            before0 = completed[0];
            prepare_access(0, line_address(10), 0);
            @(negedge clk);
            check(!draining[0], "snoop abort must release drain context");
            activate_access(0, 0);
            finish_access(0, before0);
            drain_all();
            check(drain_aborts == before_abort + 1, "directed drain abort count");
            access(1, c);
            end_trial();

            reset_environment();
            access(0, a, 1, 32'hdead_1234);
            drain_all();
            access(0, b);
            begin_trial("failed_victim_probe_repair_survives_unrelated_snoop_abort");
            reject_writes = 1;
            rejected_line = a;
            latency = 7;
            before_abort = drain_aborts;
            before_reports = reports[0];
            access(0, c, 1, 32'habcd_5678);
            before0 = completed[0];
            before1 = completed[1];
            prepare_access(0, a, 0);
            prepare_access(1, b, 0);
            @(negedge clk);
            activate_access(0, 0);
            // The peer read follows the failing victim write-back on the bus,
            // so it snoops b while the head's refill waits for its grant.
            cycles = 0;
            while (controller[0] != DCACHE_WB_LOW) begin
                @(negedge clk);
                cycles++;
                check(cycles < 200, "failed victim trial never starts its write-back");
            end
            activate_access(1, 0);
            cycles = 0;
            while (completed[0] == before0 || completed[1] == before1) begin
                @(negedge clk);
                if (completed[0] != before0) begin
                    reading[0] = 0;
                end
                if (completed[1] != before1) begin
                    reading[1] = 0;
                end
                cycles++;
                check(cycles < 2000, "failed victim and snoop abort progress timeout");
            end
            drain_all();
            check(drain_aborts == before_abort + 1 && reports[0] == before_reports + 1,
                $sformatf("failed victim trial needs a lost line and a withdrawn drain (aborts=%0d reports=%0d)",
                drain_aborts - before_abort, reports[0] - before_reports));
            end_trial();

            for (int mode = 0; mode < 2; mode++) begin
                reset_environment();
                begin_trial(mode == 0 ? "drain_refill_repairs_held_probe_then_snoop_drops_it" :
                    "drain_refill_and_snoop_repair_captured_probe");
                access(0, a, 1, 32'h1357_2468);
                cycles = 0;
                while (!(controller[0] == DCACHE_FILL_HIGH && !request_wait[0])) begin
                    @(negedge clk);
                    cycles++;
                    check(cycles < 1000, "drain final beat timeout");
                end
                before0 = completed[0];
                before1 = completed[1];
                prepare_access(0, a, 0);
                prepare_access(1, a, 1, 32'hface_cafe);
                @(negedge clk);
                probe[0] = 0;
                activate_access(1, 1);
                while (completed[1] == before1) begin
                    @(negedge clk);
                end
                writing[1] = 0;
                while (snoop_command[0] != SNOOP_INVALIDATE) begin
                    @(negedge clk);
                end
                if (mode == 1) begin
                    prepare_access(0, a, 0);
                end
                else begin
                    activate_access(0, 0);
                end
                #2;
                check(!hit[0], "invalidation suppresses the repaired hit");
                @(negedge clk);
                if (mode == 1) begin
                    activate_access(0, 0);
                end
                finish_access(0, before0);
                drain_all();
                access(1, a);
                end_trial();
            end

            reset_environment();
            access(0, a, 1, 32'h1122_3344);
            drain_all();
            begin_trial("blocking_clean_drains_private_stores_while_snooped");
            access(0, line_address(11), 1, 32'h5566_7788);
            check(!queue_empty[0], "clean trial needs a queued store");
            before_snoops = cleaning_snoops;
            clean[0] = 1;
            access(1, a);
            cycles = 0;
            while (!clean_done[0]) begin
                @(negedge clk);
                cycles++;
                check(cycles < 2000 + SCAN_EDGES, "queued clean timeout");
            end
            check(queue_empty[0] && cleaning_snoops > before_snoops,
                "clean must drain its queue while continuing to answer snoops");
            check(32'(memory_at(line_address(11))) == 32'h5566_7788, "clean leaves queued store outside memory");
            clean[0] = 0;
            repeat (2) begin
                @(negedge clk);
            end
            end_trial();
        endtask

        task automatic request_lock(input int tile,
            input logic [31:0] a);
            address[tile] = a;
            locking[tile] = 1;
        endtask

        task automatic await_lock(input int tile);
            int cycles;
            cycles = 0;
            do begin
                @(negedge clk);
                cycles++;
                check(cycles < LOCK_CYCLES,
                    $sformatf("lock tile=%0d address=%08x never takes effect", tile, address[tile]));
            end
            while (lock_wait[tile]);
        endtask

        task automatic acquire_lock(input int tile,
            input logic [31:0] a);
            request_lock(tile, a);
            await_lock(tile);
        endtask

        // A plain store retired with no lock held, to a line this cache cannot
        // write without a line transaction: one it lacks, or one another hart
        // has loaded since. The monitor above then fails any lock of this hart
        // that takes effect before that transaction completes; a transaction
        // that completes before the store does serves it too.
        task automatic retire_store(input int tile,
            input logic [31:0] a,
            input logic [31:0] data,
            input access_size_t access_size = ACCESS_WORD);
            service_line[tile] = a;
            awaiting_service[tile] = 1;
            access(tile, a, 1, data, access_size);
        endtask

        // Called after the locked write completes.
        task automatic release_lock(input int tile);
            int cycles;
            cycles = 0;
            while (!lock_wait[tile]) begin
                @(negedge clk);
                cycles++;
                check(cycles < LOCK_CYCLES,
                    $sformatf("locked write tile=%0d address=%08x never reaches its line", tile, address[tile]));
            end
            locking[tile] = 0;
            @(negedge clk);
        endtask

        task automatic locked_add(input int tile,
            input logic [31:0] a,
            input logic [31:0] increment);
            acquire_lock(tile, a);
            access(tile, a);
            atomic_old[tile] = loaded[tile];
            access(tile, a, 1, atomic_old[tile] + increment);
            release_lock(tile);
        endtask

        task automatic load_reserved(input int tile,
            input logic [31:0] a);
            access(tile, a);
            reserved[tile] = 1;
            reserved_address[tile] = a;
        endtask

        // This cache has two ways and replaces the way opposite its most
        // recent access (dcache_uarch_pkg.vh), so loads of the two other lines
        // in line 0's set evict line 0.
        task automatic evict_line_zero(input int tile);
            access(tile, line_address(1));
            access(tile, line_address(2));
            check(resident_state(tile, line_address(0)) == INVALID, "two loads of other lines in the set leave line 0 resident");
        endtask

        // The reservation is checked once the lock is in effect, so no peer
        // store can come between the check and the SC's store.
        task automatic store_conditional(input int tile,
            input logic [31:0] a,
            input logic [31:0] data,
            output bit succeeded);
            acquire_lock(tile, a);
            succeeded = reserved[tile] && reserved_address[tile][31:2] == a[31:2];
            reserved[tile] = 0;
            if (succeeded) begin
                access(tile, a, 1, data);
                release_lock(tile);
            end
            else begin
                locking[tile] = 0;
                @(negedge clk);
            end
        endtask

        // An uncached access completes only after the hart's older stores enter its cache.
        task automatic fence(input int tile);
            access(tile, IO_BASE + 32'h80 + 32'(4 * tile));
        endtask

        function automatic logic [31:0] memory_word(input logic [31:0] a);
            beat_t beat;
            beat = memory_at(a & 32'hffff_fff8);
            return a[2] ? beat[63:32] : beat[31:0];
        endfunction

        // The hart retires a store to own_line, then on the next cycle locks
        // locked_line and runs an AMO add of operand, or a locked store of
        // operand without a load, as an SC does.
        task automatic retire_then_lock(input int tile,
            input logic [31:0] own_line,
            input logic [31:0] value,
            input logic [31:0] locked_line,
            input bit amo,
            input logic [31:0] operand);
            retire_store(tile, own_line, value);
            if (amo) begin
                locked_add(tile, locked_line, operand);
            end
            else begin
                acquire_lock(tile, locked_line);
                access(tile, locked_line, 1, operand);
                release_lock(tile);
            end
        endtask

        // Each hart locks the line of the other hart's older store. Mode 0 runs
        // AMO adds and mode 1 locked stores; skew 1 starts hart 1 a cycle late.
        // Neither lock may start before its hart's store is served, and every
        // wait is bounded. Each line then holds one order of its two writes:
        // the AMO loaded the peer's store and added to it, or loaded the
        // initial word and the peer's store followed.
        task automatic crossed_lock_trials;
            logic [31:0] line[2];
            logic [31:0] retired[2];
            logic [31:0] operand[2];
            logic [31:0] final_word;
            logic [31:0] initial_value;
            line[0] = line_address(6);
            line[1] = line_address(7);
            for (int mode = 0; mode < 2; mode++) begin
                for (int skew = 0; skew < 2; skew++) begin
                    reset_environment();
                    latency = 3;
                    begin_trial($sformatf("%s_on_peer_retired_store_lines_skew_%0d",
                        mode == 0 ? "crossed_amo_locks" : "crossed_locked_stores", skew));
                    for (int tile = 0; tile < 2; tile++) begin
                        retired[tile] = 32'h5100_0000 + 32'(tile * 'h10000 + mode * 'h100 + skew);
                        operand[tile] = mode == 0 ? 32'(tile + 1) : 32'h5c00_0000 + 32'(tile * 'h10000);
                    end
                    fork
                        retire_then_lock(0, line[0], retired[0], line[1], mode == 0, operand[0]);
                        begin
                            repeat (skew) begin
                                @(negedge clk);
                            end
                            retire_then_lock(1, line[1], retired[1], line[0], mode == 0, operand[1]);
                        end
                    join
                    maintain(0);
                    maintain(1);
                    for (int tile = 0; tile < 2; tile++) begin
                        final_word = memory_word(line[1 - tile]);
                        initial_value = initial_word(line[1 - tile]);
                        if (mode == 0) begin
                            check((atomic_old[tile] == retired[1 - tile] && final_word == retired[1 - tile] + operand[tile]) ||
                                (atomic_old[tile] == initial_value && final_word == retired[1 - tile]),
                                $sformatf("tile=%0d AMO on line %08x loaded %08x, final %08x, peer store %08x",
                                    tile, line[1 - tile], atomic_old[tile], final_word, retired[1 - tile]));
                        end
                        else begin
                            check(final_word == operand[tile] || final_word == retired[1 - tile],
                                $sformatf("tile=%0d locked store to line %08x lost: final %08x", tile, line[1 - tile], final_word));
                        end
                    end
                    end_trial();
                end
            end
        endtask

        // Hart 0 loads a word as an LR, two loads of its set evict the line,
        // and the SC's store completes into the queue under a line lock. The
        // queue's refill of that line fails on beat `high` while hart 1 waits
        // to lock it. Hart 0 must receive one loss report naming the line and
        // see lock_wait rise; hart 1's lock must then take effect, and later
        // locked and plain accesses see memory without the lost store.
        task automatic failed_locked_drain_trials;
            logic [31:0] a;
            logic [31:0] line_base;
            int reports_before;
            int faults_before;
            int cycles;
            line_base = line_address(0);
            a = line_base + 32'd4;
            for (int high = 0; high < 2; high++) begin
                reset_environment();
                begin_trial($sformatf("failed_refill_of_queued_locked_store_beat_%0d", high));
                access(0, a);
                evict_line_zero(0);
                reject_reads = 1;
                rejected_read_beat = line_base + 32'(8 * high);
                reports_before = reports[0];
                faults_before = faults[0];
                acquire_lock(0, a);
                request_lock(1, a);
                access(0, a, 1, 32'h5c5c_0001);
                check(faults[0] == faults_before, "queued SC store completes with a fault");
                release_lock(0);
                cycles = 0;
                while (reports[0] == reports_before) begin
                    @(negedge clk);
                    cycles++;
                    check(cycles < LOCK_CYCLES, "failed refill of the queued SC store is never reported");
                end
                check(reports[0] == reports_before + 1 && failed_line[0] == line_base,
                    $sformatf("loss reports=%0d line=%08x for one lost store to %08x",
                        reports[0] - reports_before, failed_line[0], line_base));
                reject_reads = 0;
                await_lock(1);
                access(1, a);
                check(loaded[1] == initial_word(a), $sformatf("peer AMO loads %08x, not memory's %08x",
                    loaded[1], initial_word(a)));
                access(1, a, 1, loaded[1] + 32'd1);
                release_lock(1);
                access(0, a);
                check(loaded[0] == initial_word(a) + 32'd1, "hart 0 misses the peer AMO after its lost store");
                locked_add(0, a, 32'd1);
                check(atomic_old[0] == initial_word(a) + 32'd1, "hart 0 AMO after its lost store loads a stale word");
                end_trial();
            end
        endtask

        // Both harts load line A. Hart 1 then holds the lock on A while hart 0
        // retires a byte store into A, which therefore cannot gain write
        // permission, and hart 0 asks to lock line B. The monitor holds hart
        // 0's lock off until its store to A is served, and the lock on A keeps
        // that transaction off the fabric for LOCK_WINDOW cycles. Once hart 1
        // releases A, both atomics finish and memory holds every write.
        // Mode 0: hart 1 drops its lock without a store, as a failed SC does.
        // Mode 1: hart 1 runs an AMO on A's first word inside its lock.
        task automatic lock_behind_blocked_store_trials;
            logic [31:0] a;
            logic [31:0] b;
            logic [31:0] stored_word;
            a = line_address(13);
            b = line_address(14);
            stored_word = (initial_word(a + 32'd4) & 32'hffff_00ff) | 32'h0000_a500;
            for (int mode = 0; mode < 2; mode++) begin
                reset_environment();
                latency = 3;
                begin_trial(mode == 0 ? "lock_waits_for_store_upgrade_behind_peer_lock" :
                    "lock_waits_for_store_behind_peer_amo");
                access(0, a);
                access(1, a);
                acquire_lock(1, a);
                retire_store(0, a + 32'd5, 32'ha5, ACCESS_BYTE);
                request_lock(0, b);
                repeat (LOCK_WINDOW) begin
                    @(negedge clk);
                end
                check(awaiting_service[0], "a line transaction for A completes while hart 1 holds A's lock");
                if (mode == 1) begin
                    access(1, a);
                    atomic_old[1] = loaded[1];
                    access(1, a, 1, atomic_old[1] + 32'd1);
                    release_lock(1);
                    check(atomic_old[1] == initial_word(a), "peer AMO inside its lock loads a changed word");
                end
                else begin
                    locking[1] = 0;
                    @(negedge clk);
                end
                await_lock(0);
                access(0, b);
                atomic_old[0] = loaded[0];
                access(0, b, 1, atomic_old[0] + 32'd2);
                release_lock(0);
                check(atomic_old[0] == initial_word(b), "AMO on B loads a changed word");
                maintain(0);
                maintain(1);
                check(memory_word(a) == initial_word(a) + 32'(mode == 1),
                    $sformatf("A word 0 holds %08x", memory_word(a)));
                check(memory_word(a + 32'd4) == stored_word,
                    $sformatf("A word 1 holds %08x, expected byte store %08x", memory_word(a + 32'd4), stored_word));
                check(memory_word(b) == initial_word(b) + 32'd2, $sformatf("B holds %08x", memory_word(b)));
                end_trial();
            end
        endtask

        // Hart 0 loads a word as an LR, and two loads of its set evict the
        // line. Hart 1 then stores and completes an uncached load, so its
        // store has entered its cache. snooped is hart 0's only notice. The
        // word hart 0 loads after its SC, and memory after cleaning, must
        // match the SC's outcome.
        // Mode 0: clean eviction, word store to the reserved word; the SC fails.
        // Mode 1: dirty eviction, byte store inside the reserved word; the SC fails.
        // Mode 2: store to another line of the set; the SC may store or fail.
        task automatic evicted_reservation_trials;
            logic [31:0] a;
            logic [31:0] expected;
            logic [31:0] conditional_data;
            bit succeeded;
            a = line_address(0) + 32'd8;
            for (int mode = 0; mode < 3; mode++) begin
                reset_environment();
                begin_trial(mode == 0 ? "peer_store_to_evicted_reservation_fails_sc" :
                    (mode == 1 ? "peer_byte_store_after_dirty_eviction_fails_sc" :
                    "other_line_store_after_eviction_keeps_data"));
                expected = initial_word(a);
                conditional_data = 32'h5c00_0000 + 32'(mode);
                if (mode == 1) begin
                    access(0, a, 1, 32'h0bad_f00d);
                    fence(0);
                    expected = 32'h0bad_f00d;
                end
                load_reserved(0, a);
                evict_line_zero(0);
                case (mode)
                    0: begin
                        access(1, a, 1, 32'hfeed_0001);
                        expected = 32'hfeed_0001;
                    end

                    1: begin
                        access(1, a + 32'd1, 1, 32'h5a, ACCESS_BYTE);
                        expected = (expected & 32'hffff_00ff) | 32'h0000_5a00;
                    end

                    default: begin
                        access(1, line_address(1), 1, 32'h0dd0_0001);
                    end
                endcase
                fence(1);
                store_conditional(0, a, conditional_data, succeeded);
                if (mode == 2) begin
                    $display("COVER pair environment=%0d other_line_sc_succeeded=%0d", environment_index, succeeded);
                    if (succeeded) begin
                        expected = conditional_data;
                    end
                end
                else begin
                    check(!succeeded, "SC succeeds after a peer store to its evicted reserved line");
                end
                access(0, a);
                check(loaded[0] == expected, $sformatf("load after SC got=%08x expected=%08x", loaded[0], expected));
                maintain(0);
                maintain(1);
                check(memory_word(a) == expected,
                    $sformatf("memory after SC holds %08x, expected %08x", memory_word(a), expected));
                end_trial();
            end
        endtask

        task automatic random_stress;
            typedef enum logic [1:0] {
                D_IDLE,
                D_PROBE,
                D_ACCESS
            } driver_state_t;
            driver_state_t driver_state[MAX_TILES];
            int before_count[MAX_TILES];
            int target;
            int cycles;
            int failed_writes_before;
            int flushes_before;
            int transfers_before;
            int withdrawn;
            int line;
            int offset;
            bit store;
            access_size_t access_size;
            reset_environment();
            begin_trial("random_subword_coherence_fetch_uncached");
            random_latency = 1;
            // One conflict line is read-only; dirty flushes and evictions lose it.
            reject_writes = 1;
            rejected_line = line_address(0);
            failed_writes_before = failed_writes;
            flushes_before = flushes;
            transfers_before = transfers;
            target = total_completed + RANDOM_ACCESSES;
            cycles = 0;
            for (int tile = 0; tile < num_tiles; tile++) begin
                driver_state[tile] = D_IDLE;
            end
            while (total_completed < target) begin
                for (int tile = 0; tile < num_tiles; tile++) begin
                    case (driver_state[tile])
                        D_IDLE: begin
                            if ($urandom_range(0, 3) != 0) begin
                                line = $urandom_range(0, 5);
                                access_size = access_size_t'($urandom_range(0, 2));
                                offset = $urandom_range(0, 15);
                                if (access_size == ACCESS_WORD) begin
                                    offset &= 12;
                                end
                                else if (access_size == ACCESS_HALF) begin
                                    offset &= 14;
                                end
                                store = $urandom_range(0, 2) == 0;
                                // Each tile uses separate MMIO beats; the shared device
                                // model is byte-addressable storage.
                                prepare_access(tile, $urandom_range(0, 15) == 0 ?
                                    IO_BASE + 32'(tile * 16 + offset) : line_address(line) + 32'(offset),
                                    store, $urandom, access_size);
                                before_count[tile] = completed[tile];
                                driver_state[tile] = D_PROBE;
                                random_store[tile] = store;
                            end
                        end

                        D_PROBE: begin
                            activate_access(tile, random_store[tile]);
                            driver_state[tile] = D_ACCESS;
                        end

                        D_ACCESS: begin
                            if (completed[tile] != before_count[tile]) begin
                                reading[tile] = 0;
                                writing[tile] = 0;
                                driver_state[tile] = D_IDLE;
                            end
                        end

                        default: begin
                            $fatal(1, "invalid random driver state");
                        end
                    endcase
                    if (fetching[tile]) begin
                        if (fetch_completed[tile]) begin
                            fetching[tile] = 0;
                        end
                    end
                    else if ($urandom_range(0, 25) == 0) begin
                        fetching[tile] = 1;
                    end
                end
                @(negedge clk);
                cycles++;
                check(cycles < RANDOM_ACCESSES * 100, "random stress progress timeout");
            end
            // Finish each in-flight access before terminal cleanup.
            for (int tile = 0; tile < num_tiles; tile++) begin
                if (driver_state[tile] == D_PROBE) begin
                    activate_access(tile, random_store[tile]);
                    driver_state[tile] = D_ACCESS;
                end
                else if (driver_state[tile] == D_ACCESS && completed[tile] != before_count[tile]) begin
                    reading[tile] = 0;
                    writing[tile] = 0;
                end
            end
            while ((reading | writing) != '0) begin
                @(negedge clk);
                for (int tile = 0; tile < num_tiles; tile++) begin
                    if (completed[tile] != before_count[tile]) begin
                        reading[tile] = 0;
                        writing[tile] = 0;
                    end
                end
            end
            fetching = '0;
            halt = '1;
            while (flushed != tile_mask) begin
                @(negedge clk);
            end
            repeat (3) begin
                @(negedge clk);
            end
            for (int line_index = 0; line_index < TEST_LINES; line_index++) begin
                logic [31:0] a;
                a = line_address(line_index);
                check({memory_at(a + 32'd8), memory_at(a)} === golden_line(a),
                    $sformatf("final flushed RAM differs line=%08x", a));
            end
            for (int tile = 0; tile < num_tiles; tile++) begin
                logic [31:0] a;
                a = IO_BASE + 32'(tile * 16);
                check({memory_at(a + 32'd8), memory_at(a)} === golden_line(a), "final device memory differs");
            end
            check(failed_writes > failed_writes_before, "random stress never writes the read-only line");
            withdrawn = 0;
            for (int tile = 0; tile < num_tiles; tile++) begin
                withdrawn += withdrawals[tile];
            end
            $display("COVER random upgrades=%0d flushes=%0d transfers=%0d withdrawn_requests=%0d failed_writes=%0d",
                transactions[int'(BUS_UPGRADE)] - trial_start_transactions[int'(BUS_UPGRADE)], flushes - flushes_before,
                transfers - transfers_before, withdrawn - trial_start_withdrawals, failed_writes - failed_writes_before);
            end_trial();
        endtask

        bit random_store[MAX_TILES];
        // Each environment starts with its own scoreboard and memory history.
        task automatic run_environment;
            bit directed;
            longint span;
            queued_upgrades = 0;
            drain_aborts = 0;
            forwarding_peer_writes = 0;
            refill_probe_repairs = 0;
            snoop_probe_repairs = 0;
            supply_probe_overlaps = 0;
            memory_age = 0;
            latency = 0;
            random_latency = 0;
            reject_writes = 0;
            reject_reads = 0;
            rejected_write_half = -1;
            memory_reads = 0;
            memory_writes = 0;
            failed_writes = 0;
            failed_reads = 0;
            flushes = 0;
            transfers = 0;
            fetches = 0;
            cleaning_snoops = 0;
            halted_snoops = 0;
            total_completed = 0;
            trial_count = 0;
            previous_bus_state = IDLE;
            strict_withdrawals = 0;
            trial = "initialization";
            completed = '{default: '0};
            faults = '{default: '0};
            reports = '{default: '0};
            withdrawals = '{default: '0};
            transactions = '{default: '0};
            beats = '{default: '0};
            loaded = '{default: '0};
            atomic_old = '{default: '0};
            granted_line = '{default: '0};
            random_store = '{default: '0};
            reserved_address = '{default: '0};
            service_line = '{default: '0};
            private_count = '{default: '0};
            directed = !$test$plusargs("stress_only");
            span = THRASH_SPAN;
            if (directed || depth > 0) begin
                span = TEST_LINES_SPAN;
            end
            if (directed && depth == 0 && ERROR_TRIALS_SPAN > span) begin
                span = ERROR_TRIALS_SPAN;
            end
            if (span > limit) begin
                $display("SKIP: coherence environment=%0d: %0d sets need %0d bytes of %s; it holds %0d",
                    environment_index, NUM_SETS, span, limit_name(depth > 0), limit);
                skipped[environment_index] = 1;
                return;
            end
            if (depth == 0 && !$test$plusargs("stress_only")) begin
                transitions();
                simultaneous_stores();
                victim_race();
                snoop_edge_races();
                subwords_and_maintenance();
                error_trials();
            end
            if (depth > 0) begin
                queued_trials();
                queued_publication();
            end
            if (!$test$plusargs("stress_only")) begin
                crossed_lock_trials();
                evicted_reservation_trials();
                if (depth > 0) begin
                    failed_locked_drain_trials();
                    lock_behind_blocked_store_trials();
                end
            end
            random_stress();
            if (depth > 0) begin
                check(queued_upgrades > 0 && drain_aborts > 0 && forwarding_peer_writes > 0 &&
                    refill_probe_repairs > 0 && snoop_probe_repairs > 0, "queued coherence coverage");
                $display("COVER queue environment=%0d upgrades=%0d drain_aborts=%0d forwarding_peer_writes=%0d refill_probes=%0d snoop_probes=%0d",
                    environment_index, queued_upgrades, drain_aborts, forwarding_peer_writes,
                    refill_probe_repairs, snoop_probe_repairs);
            end
            $display("CASE coherence environment=%0d protocols=%s tiles=%0d source=%0d trials=%0d accesses=%0d upgrades=%0d flushes=%0d transfers=%0d fetches=%0d failed_writes=%0d failed_reads=%0d",
                environment_index, protocols, num_tiles, clean_line_source, trial_count, total_completed, transactions[int'(BUS_UPGRADE)],
                flushes, transfers, fetches, failed_writes, failed_reads);
            for (int tile = 0; tile < num_tiles; tile++) begin
                $display("COVER pair environment=%0d tile=%0d protocol=%s completed=%0d faults=%0d withdrawn_requests=%0d loss_reports=%0d",
                    environment_index, tile, cache_protocol[tile].name(), completed[tile], faults[tile], withdrawals[tile], reports[tile]);
            end
            $display("COVER pair environment=%0d cleaning_snoops=%0d halted_snoops=%0d", environment_index, cleaning_snoops, halted_snoops);
            for (int kind = 1; kind < 7; kind++) begin
                $display("COVER pair environment=%0d request_kind=%0d transactions=%0d beats=%0d",
                    environment_index, kind, transactions[kind], beats[kind]);
            end
        endtask

        initial begin
            finished = '1;
            for (int slot = FIRST_ENV; slot <= LAST_ENV; slot++) begin
                finished[slot] = 0;
            end
            for (int slot = FIRST_ENV; slot <= LAST_ENV; slot++) begin
                environment_index = slot;
                num_tiles = 2 + (slot % 4) / 2;
                clean_line_source = 1'(slot % 2);
                protocol_trial = (slot % 12) / 4;
                depth = slot < 12 ? 0 : 4;
                protocols = protocol_trial == 0 ? "MESI" :
                    (protocol_trial == 1 ? "MSI" : "MSI/MESI");
                limit = depth > 0 ? INSTALLED_BYTES : CACHEABLE_BYTES;
                tile_mask = num_tiles == 2 ? 3'b011 : 3'b111;
                environment_start = $time;
                run_environment();
                // Finish the last scoreboard edge before resetting the bundle.
                n_rst = 0;
                finished[slot] = 1;
                @(negedge clk);
            end
        end

        // Allow 100 maintenance scans per environment; an environment runs about 40.
        always @(negedge clk) begin
            if (running && $time - environment_start >= 10000000 + 100 * SCAN_NS) begin
                $fatal(1, "coherence timeout tiles=%0d source=%0d trial=%s completed=%0d",
                    num_tiles, clean_line_source, trial, total_completed);
            end
        end
