`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "memory_map_pkg.vh"
`include "atomic_snoop_uarch_pkg.vh"

// Atomic snooping bus and memory arbiter for NUM_TILES coherent participants
// and NUM_MASTERS bus masters that hold no line. One state machine serves one
// transaction at a time, from arbitration through its last
// beat: an instruction beat from cache_bus[tile]'s instruction channel, a
// data transaction from cache_bus[tile] qualified by coherent[tile]
// (coherent_bus_if.vh), or one masked beat from masters[master] (mmio_if.vh
// with the bus as the device; every master beat is synchronous to clk, and
// masters[].clk and n_rst are unused).
// For BUS_READ, BUS_READ_EXCLUSIVE and BUS_UPGRADE the bus first snoops every
// other cache, then picks the line's source: a cache that reports it MODIFIED
// supplies it while the bus writes the same beats to memory; a clean holder
// supplies it when CLEAN_LINE_SOURCE is FROM_PEER; otherwise memory does.
// A COHERENT_NONE data beat or master beat inside a cacheable region
// (memory_map_pkg::is_cacheable) snoops its peers: a read leaves holders
// SHARED and a write makes them INVALID. A MODIFIED holder's line is written
// to memory first, then the masked beat runs against memory, all within the
// one transaction. If memory rejects that line, the masked beat completes
// with error and reaches no target. Beats outside cacheable regions reach
// memory unsnooped.
// Requesters are served round-robin, tiles in port order and then masters, a
// tile's eligible data request before its lock request and its fetch.
// A tile's fresh lock request yields to requesters that a held lock has kept
// waiting on that line.
// A tile's lock (coherent_bus_if.vh) is granted through arbitration like a
// transaction without beats, so no other transaction is in progress when it
// takes effect. While it holds, arbitration skips every other requester's
// data request on that line except a write-back, and serves the rest.
// Arbitration registers the winner's transaction kind and address, so peer
// commands, snoop addresses and every requester's wait come from flip-flops in
// the bus rather than from another tile's request logic. A requester holds its
// request kind and line through its transaction.
// REGISTERED_REQUEST also captures each selected beat before driving
// memory_port_if.vh.
// REGISTERED_RESPONSE returns its saved completion on the following edge.
// Each enabled stage adds one cycle per beat; response staging also delays
// ownership upgrades by one cycle. Atomic ownership includes these waits.
// clk and asynchronous active-low n_rst are shared with every tile.
module atomic_snoop_bus #(
    parameter int NUM_TILES = 2,
    parameter int NUM_MASTERS = 0,
    // An interface array needs one element, so a bus without masters has one
    // port that requests nothing: tie its valid low.
    localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1,
    parameter atomic_snoop_uarch_pkg::clean_line_source_t CLEAN_LINE_SOURCE =
        atomic_snoop_uarch_pkg::CLEAN_LINE_SOURCE,
    parameter bit REGISTERED_REQUEST = atomic_snoop_uarch_pkg::REGISTERED_REQUEST,
    parameter bit REGISTERED_RESPONSE = atomic_snoop_uarch_pkg::REGISTERED_RESPONSE
) (
    input logic clk,
    input logic n_rst,
    cache_fabric_if.fabric cache_bus[NUM_TILES],
    coherent_bus_if.bus coherent[NUM_TILES],
    mmio_if.device masters[MASTER_PORTS],
    memory_port_if.requester ramif
);
    import memory_bus_pkg::*;
    import coherence_pkg::*;
    import atomic_snoop_uarch_pkg::*;

    localparam int TILE_W = NUM_TILES > 1 ? $clog2(NUM_TILES) : 1;
    typedef logic [TILE_W-1:0] tile_t;

    // Requester numbers: tiles 0..NUM_TILES-1, then master m at NUM_TILES + m.
    localparam int REQUESTERS = NUM_TILES + NUM_MASTERS;
    localparam int REQUESTER_W = REQUESTERS > 1 ? $clog2(REQUESTERS) : 1;
    typedef logic [REQUESTER_W-1:0] requester_t;

    // LOW/HIGH name the two beats of one line.
    typedef enum logic [3:0] {
        IDLE,           // Choose the next transaction.
        FETCH,          // One instruction beat from memory.
        UNCACHED,       // One masked data beat to or from memory.
        WRITEBACK_LOW,  // The owner's MODIFIED line returns to memory.
        WRITEBACK_HIGH,
        SNOOP,          // Every cache but the owner looks the owner's line up.
        READ_LOW,       // Memory supplies the line.
        READ_HIGH,
        FLUSH_LOW,      // A MODIFIED holder supplies the line; memory is written with it.
        FLUSH_HIGH,
        TRANSFER_LOW,   // A clean holder supplies the line; memory stays idle.
        TRANSFER_HIGH,
        DRAIN_LOW,      // A MODIFIED holder's line reaches memory ahead of a masked beat.
        DRAIN_HIGH,
        LOCK            // The owner's line lock takes effect.
    } state_t;

    state_t state;
    state_t next_state;
    requester_t owner; // Requester whose transaction holds the bus outside IDLE.
    requester_t search_start; // Round-robin search begins after the last served requester.
    tile_t supplier; // Cache whose snoop_line feeds FLUSH, TRANSFER and DRAIN.
    snoop_response_t strongest; // Aggregate peer answer, held from SNOOP to the last beat.
    logic all_answered;
    snoop_response_t peer_strongest;
    logic found;
    requester_t selected;
    state_t first_state; // Phase that begins the selected requester's transaction.

    // Interface arrays flattened for variable indexing by owner and supplier.
    bus_request_t requests[REQUESTERS];
    logic [31:0] addresses[REQUESTERS];
    beat_t write_beats[REQUESTERS];
    byte_mask_t masks[REQUESTERS];
    snoop_response_t responses[NUM_TILES];
    beat_t [LINE_BEATS-1:0] lines[NUM_TILES];
    logic [REQUESTERS-1:0] fetch_requests; // Zero for masters.
    logic [REQUESTERS-1:0] beat_writes; // cache_bus[].data_write; zero for masters.
    logic [31:0] fetch_addresses[REQUESTERS];
    logic [REQUESTERS-1:0] active; // Requester has an eligible data request, a lock request or a fetch.
    logic [REQUESTERS-1:0] data_blocked; // Data request on a line that another tile's lock holds.
    logic [REQUESTERS-1:0] lock_requested; // Tile asks for a lock that no other held lock covers.
    logic [NUM_TILES-1:0] lock_held; // Granted lock; clears on the edge after the tile drops lock.
    logic [NUM_TILES-1:0] locks; // coherent[].lock, flattened for variable indexing.
    logic [31:LINE_OFFSET_W] lock_lines[NUM_TILES];
    logic [NUM_TILES-1:0] lock_pending;
    logic [NUM_TILES-1:0] lock_covered;
    logic [NUM_TILES-1:0] lock_waiting; // Pending lock previously blocked by another held lock.
    logic [REQUESTERS-1:0] data_waiting; // Data transaction previously blocked by a held lock.
    logic [REQUESTERS-1:0] waiting_data_pending; // Wait flag still matches the current request.
    logic [31:LINE_OFFSET_W] waiting_data_lines[REQUESTERS];
    bus_request_t selected_request; // requests[selected], or BUS_IDLE when a lock blocks it.

    bus_request_t owner_request; // Captured at arbitration; requests[owner] holds it until the end.
    logic [31:0] lookup_address; // Owner's data address captured at arbitration; peers use its line.
    logic [31:0] owner_address;
    logic [31:0] owner_line; // Low-beat address of the owner's line.
    logic snooped_beat; // nonallocating beat inside a cacheable region
    snoop_command_t lookup_command; // Sent to every cache but the owner during SNOOP.
    logic target_done; // The beat or upgrade completes at the controller's boundary.
    logic target_error;
    logic data_complete; // The owner's data beat completes on this edge.
    logic data_error;
    logic fetch_complete; // The owner's instruction beat completes on this edge.
    logic write_failed; // Memory rejected a beat of the supplier's MODIFIED line.
    beat_t read_beat; // Beat returned to the owner: from memory or from the supplier.
    logic supplied_high; // The supplier's beat in progress is the high half of its line.

    typedef struct packed {
        bus_request_t operation; // Owner transaction kind.
        logic read;
        logic write;
        logic instruction;
        logic [31:0] address;
        beat_t write_data;
        byte_mask_t mask;
        beat_t supplied_data;
    } beat_request_t;
    beat_request_t selected_beat;
    beat_request_t arbitration_beat;
    beat_request_t request_r;
    beat_request_t memory_beat;
    logic request_valid; // Captured beat; clears when its controller phase completes.
    logic phase_active; // A memory or supplier beat is in progress.
    logic beat_available; // Current fields have crossed the optional request stage.
    logic beat_presented; // The owner presents the beat this phase needs.
    logic arbitration_fetch;
    logic transfer_phase;
    logic supply_phase;
    logic memory_complete;
    logic source_done; // Memory, supplier or lookup finishes before optional response capture.
    logic source_error;
    beat_t source_data;
    logic response_valid; // Memory is quiescent while this saved response completes its phase.
    // With REGISTERED_RESPONSE, each requester's completion of this saved
    // response is its own register, so a tile's waits do not decode owner.
    logic [REQUESTERS-1:0] data_done_r; // Data beat completes, owner_request other than BUS_UPGRADE.
    logic [REQUESTERS-1:0] upgrade_done_r;
    logic [REQUESTERS-1:0] fetch_done_r;
    logic data_done_on_source; // The owner's data beat completes when this source_done's response does.
    logic response_error;
    logic response_shared;
    beat_t response_data;
    beat_t target_data;

    assign phase_active = state != IDLE && state != SNOOP && state != LOCK;
    assign transfer_phase = state inside {TRANSFER_LOW, TRANSFER_HIGH};
    assign supply_phase = state inside {FLUSH_LOW, FLUSH_HIGH, TRANSFER_LOW, TRANSFER_HIGH};
    assign memory_beat = REGISTERED_REQUEST ? request_r : selected_beat;
    assign beat_available = !REGISTERED_REQUEST || request_valid;

    // The owner paces a write-back's high beat with data_write
    // (coherent_bus_if.vh), so neither memory nor the request stage takes it
    // before the requester presents it.
    assign beat_presented = state != WRITEBACK_HIGH || beat_writes[owner];
    assign ramif.valid = n_rst && (memory_beat.read || memory_beat.write) &&
        beat_available && !response_valid;
    assign ramif.operation = memory_beat.instruction ? MEMORY_FETCH :
        (memory_beat.write ? MEMORY_WRITE : MEMORY_READ);
    assign ramif.address = memory_beat.address;
    assign ramif.write_data = memory_beat.write_data;
    assign ramif.byte_enable = memory_beat.mask;
    assign memory_complete = ramif.valid && ramif.complete;

    // Every source shares the completion boundary, including clean transfers
    // and upgrades that leave memory idle. Saving a response removes memory
    // enables before the target can capture another operation.
    assign source_done = n_rst && !response_valid &&
        ((phase_active && beat_available &&
            (transfer_phase || memory_complete)) ||
         (state == SNOOP && owner_request == BUS_UPGRADE && all_answered));
    assign source_error = phase_active && !transfer_phase && memory_complete && ramif.error;
    assign source_data = supply_phase ? memory_beat.supplied_data : ramif.read_data;
    assign target_done = REGISTERED_RESPONSE ? response_valid : source_done;
    assign target_error = REGISTERED_RESPONSE ? response_error : source_error;
    assign target_data = REGISTERED_RESPONSE ? response_data : source_data;

    assign arbitration_fetch = first_state == FETCH;
    assign arbitration_beat = '{operation: selected_request,
        read: arbitration_fetch || selected_request inside {BUS_READ, BUS_READ_EXCLUSIVE, BUS_UNCACHED_READ},
        write: selected_request inside {BUS_WRITEBACK, BUS_UNCACHED_WRITE},
        instruction: arbitration_fetch,
        address: arbitration_fetch ? fetch_addresses[selected] : addresses[selected],
        write_data: arbitration_fetch ? '0 : write_beats[selected], mask: arbitration_fetch ? '1 : masks[selected],
        supplied_data: '0};

    // The state's completion rule below with source_error as the response
    // error. State, owner and owner_request hold from source_done until the
    // staged response completes, because only target_done advances a phase.
    // A SNOOP source_done is always an upgrade.
    always_comb begin
        case (state)
            UNCACHED, WRITEBACK_LOW, WRITEBACK_HIGH, READ_LOW, READ_HIGH, FLUSH_HIGH, TRANSFER_LOW,
                TRANSFER_HIGH: begin
                data_done_on_source = 1'b1;
            end

            FLUSH_LOW: begin
                data_done_on_source = !source_error;
            end

            DRAIN_LOW, DRAIN_HIGH: begin
                data_done_on_source = source_error;
            end

            default: begin
                data_done_on_source = 1'b0;
            end
        endcase
    end

    always_ff @(posedge clk or negedge n_rst) begin : beat_registers
        if (!n_rst) begin
            request_r <= '0;
            request_valid <= 1'b0;
            response_valid <= 1'b0;
            data_done_r <= '0;
            upgrade_done_r <= '0;
            fetch_done_r <= '0;
            response_error <= 1'b0;
            response_shared <= 1'b0;
            response_data <= '0;
        end
        else begin
            // Arbitration preloads the beat register with memory enables
            // still off; beat capture then sets request_valid with the
            // selected supplier or next beat.
            if (REGISTERED_REQUEST && state == IDLE && found) begin
                request_r <= arbitration_beat;
            end
            else if (REGISTERED_REQUEST && phase_active && !request_valid && beat_presented) begin
                request_r <= selected_beat;
                request_valid <= 1'b1;
            end
            if (phase_active && target_done) begin
                request_valid <= 1'b0;
            end

            response_valid <= REGISTERED_RESPONSE && source_done;
            for (int requester = 0; requester < REQUESTERS; requester++) begin
                data_done_r[requester] <= REGISTERED_RESPONSE && source_done &&
                    owner == requester_t'(requester) && data_done_on_source;
                upgrade_done_r[requester] <= REGISTERED_RESPONSE && source_done &&
                    owner == requester_t'(requester) && state == SNOOP;
                fetch_done_r[requester] <= REGISTERED_RESPONSE && source_done &&
                    owner == requester_t'(requester) && state == FETCH;
            end
            if (REGISTERED_RESPONSE && source_done) begin
                response_error <= source_error;
                response_data <= source_data;
                response_shared <= state == SNOOP ? peer_strongest > SNOOP_MISS : strongest > SNOOP_MISS;
            end
        end
    end

    initial begin
        assert (NUM_TILES > 0 && NUM_MASTERS >= 0)
        else begin
            $fatal(1, "atomic_snoop_bus requires NUM_TILES > 0 and NUM_MASTERS >= 0");
        end
    end

    for (genvar tile = 0; tile < NUM_TILES; tile++) begin : ports
        wire owned = owner == requester_t'(tile);
        wire cacheable = memory_map_pkg::is_cacheable(cache_bus[tile].data_address);
        always_comb begin
            case (coherent[tile].request)
                COHERENT_READ: begin
                    requests[tile] = BUS_READ;
                end

                COHERENT_READ_EXCLUSIVE: begin
                    requests[tile] = BUS_READ_EXCLUSIVE;
                end

                COHERENT_WRITEBACK: begin
                    requests[tile] = BUS_WRITEBACK;
                end

                COHERENT_UPGRADE: begin
                    requests[tile] = BUS_UPGRADE;
                end

                default: begin
                    if (cache_bus[tile].data_write) begin
                        if (cacheable) begin
                            requests[tile] = BUS_SNOOPED_WRITE;
                        end
                        else begin
                            requests[tile] = BUS_UNCACHED_WRITE;
                        end
                    end
                    else if (cache_bus[tile].data_read) begin
                        if (cacheable) begin
                            requests[tile] = BUS_SNOOPED_READ;
                        end
                        else begin
                            requests[tile] = BUS_UNCACHED_READ;
                        end
                    end
                    else begin
                        requests[tile] = BUS_IDLE;
                    end
                end
            endcase
        end
        assign addresses[tile] = cache_bus[tile].data_address;
        assign write_beats[tile] = cache_bus[tile].data_write_data;
        assign masks[tile] = cache_bus[tile].data_mask;
        assign responses[tile] = coherent[tile].snoop_response;
        assign lines[tile] = coherent[tile].snoop_line;
        assign fetch_requests[tile] = cache_bus[tile].instruction_read;
        assign beat_writes[tile] = cache_bus[tile].data_write;
        assign fetch_addresses[tile] = cache_bus[tile].instruction_address;
        assign locks[tile] = coherent[tile].lock;
        assign lock_lines[tile] = coherent[tile].lock_address[31:LINE_OFFSET_W];
        assign coherent[tile].lock_wait = !lock_held[tile];

        // Another tile's held lock on the same line keeps this tile from a
        // new lock there and from every data transaction except a write-back.
        assign lock_pending[tile] = locks[tile] && !lock_held[tile];
        always_comb begin
            logic data_covered;
            lock_covered[tile] = 1'b0;
            data_covered = 1'b0;
            for (int holder = 0; holder < NUM_TILES; holder++) begin
                if (holder != tile && lock_held[holder]) begin
                    if (lock_lines[holder] == lock_lines[tile]) begin
                        lock_covered[tile] = 1'b1;
                    end

                    if (lock_lines[holder] == addresses[tile][31:LINE_OFFSET_W]) begin
                        data_covered = 1'b1;
                    end
                end
            end
            data_blocked[tile] = data_covered && requests[tile] != BUS_WRITEBACK;
        end
        // A fetch can consume a waiter's round-robin turn while a lock holds
        // its line. Preserve its opportunity after release by making fresh
        // locks on that line yield. Waiters themselves use round-robin order.
        always_comb begin
            logic lock_yields;
            lock_yields = 1'b0;
            for (int waiter = 0; waiter < NUM_TILES; waiter++) begin
                if (waiter != tile && lock_waiting[waiter] && lock_pending[waiter] &&
                        lock_lines[waiter] == lock_lines[tile]) begin
                    lock_yields = 1'b1;
                end
            end
            for (int waiter = 0; waiter < REQUESTERS; waiter++) begin
                if (waiter != tile && waiting_data_pending[waiter] &&
                        waiting_data_lines[waiter] == lock_lines[tile]) begin
                    lock_yields = 1'b1;
                end
            end
            lock_requested[tile] = lock_pending[tile] && !lock_covered[tile] &&
                (lock_waiting[tile] || !lock_yields);
        end
        assign active[tile] = (requests[tile] != BUS_IDLE && !data_blocked[tile]) || lock_requested[tile] ||
            fetch_requests[tile];

        // A staged completion's error is response_error in every state.
        wire data_done = REGISTERED_RESPONSE ? data_done_r[tile] :
            owned && data_complete && owner_request != BUS_UPGRADE;
        wire fetch_done = REGISTERED_RESPONSE ? fetch_done_r[tile] : owned && fetch_complete;
        assign cache_bus[tile].data_wait = !data_done;
        assign coherent[tile].upgrade_wait = REGISTERED_RESPONSE ? !upgrade_done_r[tile] :
            !(owned && data_complete && owner_request == BUS_UPGRADE);
        assign cache_bus[tile].data_error = data_done && (REGISTERED_RESPONSE ? response_error : data_error);
        assign cache_bus[tile].data_read_data = read_beat;
        assign coherent[tile].shared = REGISTERED_RESPONSE ? response_shared : strongest > SNOOP_MISS;
        assign coherent[tile].snoop_address = lookup_address;

        // The owner is never snooped. Only the supplier learns of a failed flush.
        always_comb begin
            coherent[tile].snoop_command = SNOOP_NONE;
            if (!owned) begin
                coherent[tile].snoop_command = lookup_command;
                if (write_failed && supplier == tile_t'(tile)) begin
                    coherent[tile].snoop_command = SNOOP_WRITE_FAILED;
                end
            end
        end

        assign cache_bus[tile].instruction_wait = !fetch_done;
        assign cache_bus[tile].instruction_error = fetch_done && target_error;
        assign cache_bus[tile].instruction_data = target_data;
    end

    // A master names no transaction kind: its address decides whether the
    // beat is snooped. It is never snooped itself and never fetches.
    for (genvar master = 0; master < MASTER_PORTS; master++) begin : master_ports
        if (master < NUM_MASTERS) begin : connected
            localparam int REQUESTER = NUM_TILES + master;
            wire owned = owner == requester_t'(REQUESTER);
            always_comb begin
                requests[REQUESTER] = BUS_IDLE;
                if (masters[master].valid) begin
                    if (memory_map_pkg::is_cacheable(masters[master].address)) begin
                        requests[REQUESTER] = masters[master].write ? BUS_SNOOPED_WRITE : BUS_SNOOPED_READ;
                    end
                    else begin
                        requests[REQUESTER] = masters[master].write ? BUS_UNCACHED_WRITE : BUS_UNCACHED_READ;
                    end
                end
            end
            assign addresses[REQUESTER] = masters[master].address;
            assign write_beats[REQUESTER] = masters[master].write_data;
            assign masks[REQUESTER] = masters[master].byte_enable;
            assign fetch_requests[REQUESTER] = 1'b0;
            assign beat_writes[REQUESTER] = 1'b0;
            assign fetch_addresses[REQUESTER] = '0;
            assign lock_requested[REQUESTER] = 1'b0;

            // Every held lock keeps the master's beat off its line.
            always_comb begin
                data_blocked[REQUESTER] = 1'b0;
                for (int holder = 0; holder < NUM_TILES; holder++) begin
                    if (lock_held[holder] && lock_lines[holder] == addresses[REQUESTER][31:LINE_OFFSET_W]) begin
                        data_blocked[REQUESTER] = 1'b1;
                    end
                end
            end
            assign active[REQUESTER] = requests[REQUESTER] != BUS_IDLE && !data_blocked[REQUESTER];

            wire data_done = REGISTERED_RESPONSE ? data_done_r[REQUESTER] : owned && data_complete;
            assign masters[master].ready = data_done;
            assign masters[master].error = data_done && (REGISTERED_RESPONSE ? response_error : data_error);
            assign masters[master].read_data = read_beat;
        end
        else begin : unused
            assign masters[master].ready = 1'b0;
            assign masters[master].error = 1'b0;
            assign masters[master].read_data = '0;
        end
    end

    for (genvar requester = 0; requester < REQUESTERS; requester++) begin : waiting_data
        // A cache can withdraw or replace a request while handling a snoop.
        assign waiting_data_pending[requester] = data_waiting[requester] &&
            requests[requester] != BUS_IDLE && requests[requester] != BUS_WRITEBACK &&
            waiting_data_lines[requester] == addresses[requester][31:LINE_OFFSET_W];
    end

    assign owner_address = addresses[owner];
    assign owner_line = {owner_address[31:LINE_OFFSET_W], {LINE_OFFSET_W{1'b0}}};
    assign snooped_beat = owner_request inside {BUS_SNOOPED_READ, BUS_SNOOPED_WRITE};

    // Round-robin arbitration: the first active requester at or after search_start.
    always_comb begin
        found = 1'b0;
        selected = search_start;
        for (int offset = 0; offset < REQUESTERS; offset++) begin
            if (!found && active[(int'(search_start) + offset) % REQUESTERS]) begin
                found = 1'b1;
                selected = requester_t'((int'(search_start) + offset) % REQUESTERS);
            end
        end
    end

    // A tile's eligible data request wins over its lock request, and both
    // win over its own fetch.
    assign selected_request = data_blocked[selected] ? BUS_IDLE : requests[selected];

    always_comb begin
        case (selected_request)
            BUS_IDLE: begin
                first_state = lock_requested[selected] ? LOCK : FETCH;
            end

            BUS_WRITEBACK: begin
                first_state = WRITEBACK_LOW;
            end

            BUS_UNCACHED_READ, BUS_UNCACHED_WRITE: begin
                first_state = UNCACHED;
            end

            default: begin
                first_state = SNOOP;
            end
        endcase
    end

    // Snoop summary over every cache but the owner. The loop runs downward so
    // the lowest-numbered clean holder becomes the supplier.
    logic dirty_found;
    logic clean_found;
    tile_t dirty_tile;
    tile_t clean_tile;

    always_comb begin
        all_answered = 1'b1;
        peer_strongest = SNOOP_MISS;
        dirty_found = 1'b0;
        clean_found = 1'b0;
        dirty_tile = '0;
        clean_tile = '0;
        for (int tile = NUM_TILES - 1; tile >= 0; tile--) begin
            if (requester_t'(tile) != owner) begin
                if (responses[tile] == SNOOP_PENDING) begin
                    all_answered = 1'b0;
                end

                if (responses[tile] > peer_strongest) begin
                    peer_strongest = responses[tile];
                end

                if (responses[tile] == SNOOP_DIRTY) begin
                    dirty_found = 1'b1;
                    dirty_tile = tile_t'(tile);
                end

                if (responses[tile] == SNOOP_CLEAN) begin
                    clean_found = 1'b1;
                    clean_tile = tile_t'(tile);
                end
            end
        end
    end

    assign supplied_high = state inside {FLUSH_HIGH, TRANSFER_HIGH};

    // States of one transaction, by the winner's request (first_state picks
    // the first; a beat state advances on target_done; every path ends in
    // IDLE):
    //   instruction fetch      FETCH
    //   lock request           LOCK; lock_held sets on that edge
    //   BUS_UNCACHED_*         UNCACHED
    //   BUS_WRITEBACK          WRITEBACK_LOW, WRITEBACK_HIGH
    //   BUS_UPGRADE            SNOOP, completing once every peer has answered
    //   BUS_READ,              SNOOP, then by the peers' answers: FLUSH_LOW,
    //   BUS_READ_EXCLUSIVE     FLUSH_HIGH from a MODIFIED peer; TRANSFER_LOW,
    //                          TRANSFER_HIGH from a clean peer with FROM_PEER;
    //                          otherwise READ_LOW, READ_HIGH
    //   BUS_SNOOPED_*          SNOOP, then DRAIN_LOW, DRAIN_HIGH when a peer
    //                          holds the line MODIFIED, then UNCACHED
    // A rejected beat completes the owner's beat with error and returns to
    // IDLE, except FLUSH_LOW, which continues at READ_LOW without an owner
    // completion. A rejected FLUSH or DRAIN beat also sends
    // SNOOP_WRITE_FAILED to the supplier. The owner sees each completion
    // (data_wait, upgrade_wait, instruction_wait or a master's ready) from
    // data_complete and fetch_complete or, with REGISTERED_RESPONSE, from the
    // *_done_r bits.
    // IDLE separates every two transactions, which gives the cache just served
    // one edge to complete its hart access before it can be snooped again.
    always_comb begin
        next_state = state;
        selected_beat = '{operation: owner_request, read: 1'b0, write: 1'b0, instruction: 1'b0,
            address: owner_address, write_data: write_beats[owner], mask: '1,
            supplied_data: lines[supplier][supplied_high]};
        lookup_command = SNOOP_NONE;
        data_complete = 1'b0;
        data_error = 1'b0;
        fetch_complete = 1'b0;
        write_failed = 1'b0;
        read_beat = target_data;

        case (state)
            IDLE: begin
                if (found) begin
                    next_state = first_state;
                end
            end

            FETCH: begin
                // The independent data channel can change while this fetch waits.
                selected_beat.write_data = '0;
                selected_beat.read = 1'b1;
                selected_beat.instruction = 1'b1;
                selected_beat.address = fetch_addresses[owner];
                if (target_done) begin
                    fetch_complete = 1'b1;
                    next_state = IDLE;
                end
            end

            UNCACHED: begin
                selected_beat.read = owner_request inside {BUS_UNCACHED_READ, BUS_SNOOPED_READ};
                selected_beat.write = owner_request inside {BUS_UNCACHED_WRITE, BUS_SNOOPED_WRITE};
                selected_beat.mask = masks[owner];
                if (target_done) begin
                    data_complete = 1'b1;
                    data_error = target_error;
                    next_state = IDLE;
                end
            end

            // A failed low beat ends the write-back; the cache drops the line.
            WRITEBACK_LOW: begin
                selected_beat.write = 1'b1;
                if (target_done) begin
                    data_complete = 1'b1;
                    data_error = target_error;
                    next_state = target_error ? IDLE : WRITEBACK_HIGH;
                end
            end

            // The high beat waits while the owner holds data_write low.
            WRITEBACK_HIGH: begin
                selected_beat.write = beat_presented;
                if (target_done) begin
                    data_complete = 1'b1;
                    data_error = target_error;
                    next_state = IDLE;
                end
            end

            // The command stays until every other cache has answered. An
            // upgrade needs no data and completes here: target_done already
            // includes all_answered, and a staged response follows an edge
            // where every peer had answered and still holds that answer, so
            // peer responses stay off the requester's upgrade_wait. A
            // nonallocating beat accesses memory after a MODIFIED holder's
            // line reaches it.
            SNOOP: begin
                lookup_command = owner_request inside {BUS_READ, BUS_SNOOPED_READ} ? SNOOP_READ : SNOOP_INVALIDATE;
                if (owner_request == BUS_UPGRADE) begin
                    if (target_done) begin
                        data_complete = 1'b1;
                        next_state = IDLE;
                    end
                end
                else if (all_answered) begin
                    if (snooped_beat) begin
                        next_state = dirty_found ? DRAIN_LOW : UNCACHED;
                    end
                    else if (dirty_found) begin
                        next_state = FLUSH_LOW;
                    end
                    else if (clean_found && CLEAN_LINE_SOURCE == FROM_PEER) begin
                        next_state = TRANSFER_LOW;
                    end
                    else begin
                        next_state = READ_LOW;
                    end
                end
            end

            READ_LOW: begin
                selected_beat.read = 1'b1;
                if (target_done) begin
                    data_complete = 1'b1;
                    data_error = target_error;
                    next_state = target_error ? IDLE : READ_HIGH;
                end
            end

            READ_HIGH: begin
                selected_beat.read = 1'b1;
                if (target_done) begin
                    data_complete = 1'b1;
                    data_error = target_error;
                    next_state = IDLE;
                end
            end

            // The owner consumes the supplier's beat after a successful memory
            // write. A rejected low beat falls back before any owner completion,
            // including while a response is staged.
            FLUSH_LOW: begin
                selected_beat.write = 1'b1;
                selected_beat.write_data = lines[supplier][0];
                if (target_done) begin
                    if (target_error) begin
                        write_failed = 1'b1;
                        next_state = READ_LOW;
                    end
                    else begin
                        data_complete = 1'b1;
                        next_state = FLUSH_HIGH;
                    end
                end
            end

            // The owner already holds the low beat, so a rejected high beat
            // fails its transaction.
            FLUSH_HIGH: begin
                selected_beat.write = 1'b1;
                selected_beat.write_data = lines[supplier][1];
                if (target_done) begin
                    data_complete = 1'b1;
                    data_error = target_error;
                    write_failed = target_error;
                    next_state = IDLE;
                end
            end

            TRANSFER_LOW: begin
                if (target_done) begin
                    data_complete = 1'b1;
                    next_state = TRANSFER_HIGH;
                end
            end

            TRANSFER_HIGH: begin
                if (target_done) begin
                    data_complete = 1'b1;
                    next_state = IDLE;
                end
            end

            // The supplier has already made its line SHARED or INVALID, so
            // memory must take both beats before the owner's beat. A rejected
            // beat loses the line: the supplier drops it, and the owner's beat
            // completes with error without reaching memory, so the owner never
            // reports success over data that was lost.
            DRAIN_LOW: begin
                selected_beat.write = 1'b1;
                selected_beat.address = owner_line;
                selected_beat.write_data = lines[supplier][0];
                if (target_done) begin
                    if (target_error) begin
                        write_failed = 1'b1;
                        data_complete = 1'b1;
                        data_error = 1'b1;
                        next_state = IDLE;
                    end
                    else begin
                        next_state = DRAIN_HIGH;
                    end
                end
            end

            DRAIN_HIGH: begin
                selected_beat.write = 1'b1;
                selected_beat.address = owner_line | 32'd8; // High beat of the 16-byte line.
                selected_beat.write_data = lines[supplier][1];
                if (target_done) begin
                    if (target_error) begin
                        write_failed = 1'b1;
                        data_complete = 1'b1;
                        data_error = 1'b1;
                        next_state = IDLE;
                    end
                    else begin
                        next_state = UNCACHED;
                    end
                end
            end

            // The lock registers on this edge; no beat runs.
            LOCK: begin
                next_state = IDLE;
            end

            default: begin
                next_state = IDLE;
            end
        endcase
    end

    // Transaction context: IDLE loads the winner, its data request kind and
    // its data address as the snoop lookup_address; fetch and lock beats take
    // their address from the owner's fetch or lock signals instead. SNOOP
    // loads the supplier and aggregate answer once every peer has answered;
    // the return to IDLE moves the round-robin start past the owner.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= IDLE;
            owner <= '0;
            owner_request <= BUS_IDLE;
            lookup_address <= '0;
            search_start <= '0;
            supplier <= '0;
            strongest <= SNOOP_MISS;
            lock_held <= '0;
            lock_waiting <= '0;
            data_waiting <= '0;
            for (int requester = 0; requester < REQUESTERS; requester++) begin
                waiting_data_lines[requester] <= '0;
            end
        end
        else begin
            state <= next_state;
            if (state == IDLE && found) begin
                owner <= selected;
                owner_request <= selected_request;
                lookup_address <= addresses[selected];
            end

            // A lock that falls clears its grant, even on its own LOCK edge.
            for (int tile = 0; tile < NUM_TILES; tile++) begin
                lock_held[tile] <= locks[tile] &&
                    (lock_held[tile] || (state == LOCK && owner == requester_t'(tile)));

                // Fetches and data transactions do not serve a waiting lock.
                lock_waiting[tile] <= lock_pending[tile] &&
                    (lock_covered[tile] || (lock_waiting[tile] &&
                        !(state == IDLE && found && selected == requester_t'(tile) && first_state == LOCK)));
            end

            // Record only active, blocked data requests. Arbitration of that
            // transaction clears its priority; an intervening fetch or lock
            // grant leaves the data request waiting.
            for (int requester = 0; requester < REQUESTERS; requester++) begin
                if (data_blocked[requester] && requests[requester] != BUS_IDLE) begin
                    data_waiting[requester] <= 1'b1;
                    waiting_data_lines[requester] <= addresses[requester][31:LINE_OFFSET_W];
                end
                else begin
                    data_waiting[requester] <= waiting_data_pending[requester] &&
                        !(state == IDLE && found && selected == requester_t'(requester) &&
                            !(first_state inside {FETCH, LOCK}));
                end
            end

            if (state == SNOOP && all_answered) begin
                strongest <= peer_strongest;
                supplier <= dirty_found ? dirty_tile : clean_tile;
            end

            // The MODIFIED holder was the only holder and has dropped the
            // line, so the owner's copy from memory is the only one.
            if (state == FLUSH_LOW && write_failed) begin
                strongest <= SNOOP_MISS;
            end

            if (state != IDLE && next_state == IDLE) begin
                search_start <= owner == requester_t'(REQUESTERS - 1) ? '0 : owner + 1'b1;
            end
        end
    end

`ifndef SYNTHESIS
    logic line_state; // The owner transfers a line beat in this state.
    logic high_state;
    logic [NUM_TILES-1:0] dirty_holders;
    logic illegal_holders; // simulation diagnostic sampled by the holder assertion
    assign line_state = state inside {WRITEBACK_LOW, WRITEBACK_HIGH, READ_LOW, READ_HIGH,
        FLUSH_LOW, FLUSH_HIGH, TRANSFER_LOW, TRANSFER_HIGH};
    assign high_state = state inside {WRITEBACK_HIGH, READ_HIGH, FLUSH_HIGH, TRANSFER_HIGH};

    // Registered completions equal the state machine's completion decision.
    for (genvar requester = 0; requester < REQUESTERS; requester++) begin : completion_checks
        wire owned = owner == requester_t'(requester);
        wire registered_match = data_done_r[requester] == (owned && data_complete && owner_request != BUS_UPGRADE) &&
            upgrade_done_r[requester] == (owned && data_complete && owner_request == BUS_UPGRADE) &&
            fetch_done_r[requester] == (owned && fetch_complete) &&
            (!data_done_r[requester] || data_error == response_error);
        always @(posedge clk) begin
            if (n_rst) begin
                assert (!REGISTERED_RESPONSE || registered_match)
                else begin
                    $fatal(1, "Requester %0d registered completion disagrees with the bus state", requester);
                end
            end
        end
    end

    for (genvar tile = 0; tile < NUM_TILES; tile++) begin : port_checks
        assign dirty_holders[tile] = requester_t'(tile) != owner && responses[tile] == SNOOP_DIRTY;
        always @(posedge clk) begin
            if (n_rst) begin
                assert (!(cache_bus[tile].data_read && cache_bus[tile].data_write) &&
                    (coherent[tile].request != COHERENT_UPGRADE ||
                        (!cache_bus[tile].data_read && !cache_bus[tile].data_write)))
                else begin
                    $fatal(1, "Tile %0d drives incompatible data/coherence enables", tile);
                end
            end
        end
    end

    assign illegal_holders = n_rst && state == SNOOP && all_answered &&
        (!$onehot0(dirty_holders) || (dirty_found && (clean_found || owner_request == BUS_UPGRADE)));

    always @(posedge clk) begin
        if (n_rst && state != IDLE && state != FETCH && state != LOCK) begin
            assert (requests[owner] != BUS_IDLE && requests[owner] == owner_request)
            else begin
                $fatal(1, "Requester %0d changes its request kind during its own transaction", owner);
            end
        end

        if (n_rst && line_state) begin
            assert (owner_address[3] == high_state)
            else begin
                $fatal(1, "Tile %0d presents the wrong beat of its line", owner);
            end
        end

        if (n_rst && state == SNOOP && all_answered) begin
            assert (!illegal_holders)
            else begin
                $fatal(1, "A MODIFIED line at %08x has a second holder", owner_address);
            end
        end
    end
`endif
endmodule
