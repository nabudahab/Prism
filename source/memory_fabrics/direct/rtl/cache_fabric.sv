`include "memory_bus_pkg.vh"
`include "memory_map_pkg.vh"

`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"

// Single-tile arbiter from cache_fabric_if.vh, plus NUM_MASTERS bus masters,
// to memory_port_if.vh. Between the tile's channels, data has priority when
// idle and the selected channel holds ownership through completion; selection
// reaches the target before the first capture edge. clk and asynchronous
// active-low n_rst serve every port. Requesters clear their enables with this
// shared reset (cache_fabric_if.vh).
// coherent is the tile's coherence sideband (coherent_bus_if.vh). With
// NUM_MASTERS = 0 the fabric ties every bus-to-cache input to zero, as for a
// system with no peer. masters[] are mmio_if.vh hosts synchronous to clk;
// their clk and n_rst are unused, and the sole placeholder element of a
// fabric without masters must hold valid low.
// A master beat inside a cacheable region (memory_map_pkg::is_cacheable)
// snoops the tile first: a read leaves the tile's line SHARED and a write
// invalidates it. A MODIFIED line reaches memory before the masked beat, and
// a rejected line completes the master's beat with error without running it.
// Beats outside cacheable regions run unsnooped. Masters are served in
// round-robin order and alternate with the tile: a master waiting when a tile
// beat completes goes next. A master starts only between the tile's
// transactions, never between the beats of a line, and never on a line the
// tile locks. Each master transaction ends in an idle cycle; a rejected line
// adds one before it, in which the tile can withdraw or replace its request.
module cache_fabric #(
    parameter int NUM_MASTERS = 0,
    // An interface array needs one element, so a fabric without masters has
    // one port that requests nothing.
    localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1
) (
    input logic clk,
    input logic n_rst,
    cache_fabric_if.fabric cache_bus,
    coherent_bus_if.bus coherent,
    mmio_if.device masters[MASTER_PORTS],
    memory_port_if.requester ramif
);
    import memory_bus_pkg::*;
    import coherence_pkg::*;

    localparam int MASTER_W = MASTER_PORTS > 1 ? $clog2(MASTER_PORTS) : 1;
    typedef logic [MASTER_W-1:0] master_t;

    // States of a master transaction. IDLE leaves the port to the tile.
    typedef enum logic [2:0] {
        IDLE,        // The tile owns the port; a master may be granted.
        SNOOP,       // The tile looks the master's line up.
        DRAIN,       // The tile's MODIFIED line reaches memory ahead of the beat.
        BEAT,        // The master's masked beat.
        SETTLE       // The tile updates its request after SNOOP_WRITE_FAILED.
    } state_t;

    logic pending;
    logic selected_data;
    logic data_active;
    logic data_owner;
    logic tile_valid; // the tile's selected channel requests the port
    logic tile_held; // a master owns the port or takes it on this edge
    logic tile_port; // the tile's beat is on the port
    logic complete;

    state_t state;
    state_t next_state;
    master_t owner; // master whose transaction holds the port outside IDLE
    master_t search_start; // round-robin search begins here
    logic found;
    master_t selected;
    logic grant; // the selected master takes the port on this edge
    logic master_turn; // a master waited through a tile beat and goes next
    logic line_open; // The tile has completed a nonfinal beat of its line.
    logic line_request;
    logic tile_upgrade; // the tile requests sole ownership of a SHARED line
    logic lock_held; // the tile's lock is in effect
    logic [31:LINE_OFFSET_W] owner_line;
    line_beat_t drain_beat;
    localparam line_beat_t LAST_BEAT = line_beat_t'(LINE_BEATS - 1);

    // Master ports flattened for variable indexing by owner.
    logic [MASTER_PORTS-1:0] master_valid;
    logic [MASTER_PORTS-1:0] master_write;
    logic [MASTER_PORTS-1:0] master_ready;
    logic [31:0] master_address[MASTER_PORTS];
    beat_t master_data[MASTER_PORTS];
    byte_mask_t master_mask[MASTER_PORTS];
    logic [MASTER_PORTS-1:0] eligible; // valid and off the tile's locked line

    assign data_active = cache_bus.data_read || cache_bus.data_write;
    assign data_owner = pending ? selected_data : data_active;
    assign tile_valid = data_owner ? data_active : cache_bus.instruction_read;
    assign tile_held = state != IDLE || grant;
    assign tile_port = !tile_held;
    assign complete = ramif.valid && ramif.complete;
    assign line_request = coherent.request inside {COHERENT_READ, COHERENT_READ_EXCLUSIVE, COHERENT_WRITEBACK};
    assign tile_upgrade = coherent.request == COHERENT_UPGRADE;
    assign owner_line = master_address[owner][31:LINE_OFFSET_W];

    // The grant is captured alongside the target command, so holding ownership
    // adds no request stage. Each channel holds its own fields while waiting.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            pending <= 1'b0;
            selected_data <= 1'b0;
        end
        else if (tile_port && complete) begin
            pending <= 1'b0;
        end
        else if (tile_port && ramif.valid) begin
            pending <= 1'b1;
            selected_data <= data_owner;
        end
    end

    // Port multiplexer: the tile's selected channel, or a master phase.
    always_comb begin
        ramif.valid = tile_port && tile_valid;
        ramif.operation = data_owner ? (cache_bus.data_write ? MEMORY_WRITE : MEMORY_READ) : MEMORY_FETCH;
        ramif.address = data_owner ? cache_bus.data_address : cache_bus.instruction_address;
        ramif.write_data = data_owner ? cache_bus.data_write_data : '0;
        ramif.byte_enable = data_owner ? cache_bus.data_mask : 8'hff;
        case (state)
            DRAIN: begin
                ramif.valid = 1'b1;
                ramif.operation = MEMORY_WRITE;
                ramif.address = {owner_line, {LINE_OFFSET_W{1'b0}}} |
                    (32'(drain_beat) << $clog2(BEAT_BYTES));
                ramif.write_data = coherent.snoop_line[drain_beat];
                ramif.byte_enable = '1;
            end

            BEAT: begin
                ramif.valid = 1'b1;
                ramif.operation = master_write[owner] ? MEMORY_WRITE : MEMORY_READ;
                ramif.address = master_address[owner];
                ramif.write_data = master_data[owner];
                ramif.byte_enable = master_mask[owner];
            end

            default: begin
            end
        endcase
    end

    assign cache_bus.data_read_data = ramif.read_data;
    assign cache_bus.instruction_data = ramif.read_data;

    // Only the channel that owns the beat observes completion.
    assign cache_bus.data_error = tile_port && data_owner && complete && ramif.error;
    assign cache_bus.data_wait = !(tile_port && data_owner && complete);
    assign cache_bus.instruction_error = tile_port && !data_owner && cache_bus.instruction_read && complete &&
        ramif.error;
    assign cache_bus.instruction_wait = !(tile_port && !data_owner && cache_bus.instruction_read && complete);

    for (genvar master = 0; master < MASTER_PORTS; master++) begin : master_ports
        if (master < NUM_MASTERS) begin : connected
            assign master_valid[master] = masters[master].valid;
            assign master_write[master] = masters[master].write;
            assign master_address[master] = masters[master].address;
            assign master_data[master] = masters[master].write_data;
            assign master_mask[master] = masters[master].byte_enable;
            assign masters[master].ready = master_ready[master];
            assign masters[master].error = master_ready[master] && ramif.error;
            assign masters[master].read_data = ramif.read_data;
        end
        else begin : unused
            assign master_valid[master] = 1'b0;
            assign master_write[master] = 1'b0;
            assign master_address[master] = '0;
            assign master_data[master] = '0;
            assign master_mask[master] = '0;
            assign masters[master].ready = 1'b0;
            assign masters[master].error = 1'b0;
            assign masters[master].read_data = '0;
        end

        // The tile's lock, held or still waiting, keeps a master off its line.
        assign eligible[master] = master_valid[master] &&
            !(coherent.lock && coherent.lock_address[31:LINE_OFFSET_W] == master_address[master][31:LINE_OFFSET_W]);
    end

    if (NUM_MASTERS == 0) begin : private_tile
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = SNOOP_NONE;
        assign coherent.snoop_address = '0;
        assign master_ready = '0;
        assign found = 1'b0;
        assign selected = '0;
        assign grant = 1'b0;
        assign next_state = IDLE;
        assign state = IDLE;
        assign owner = '0;
        assign search_start = '0;
        assign master_turn = 1'b0;
        assign line_open = 1'b0;
        assign drain_beat = '0;
        assign lock_held = 1'b0;
    end
    else begin : snooping
        // No other cache holds a line, so refills install EXCLUSIVE under MESI.
        assign coherent.shared = 1'b0;
        assign coherent.snoop_address = master_address[owner];
        assign coherent.lock_wait = !lock_held;

        // An upgrade waits out a master transaction and the edge that grants
        // one, so the tile completes no transaction on the edge before a snoop.
        assign coherent.upgrade_wait = tile_held;

        // Round-robin search for an eligible master at or after search_start.
        always_comb begin
            found = 1'b0;
            selected = search_start;
            for (int offset = 0; offset < NUM_MASTERS; offset++) begin
                if (!found && eligible[(int'(search_start) + offset) % NUM_MASTERS]) begin
                    found = 1'b1;
                    selected = master_t'((int'(search_start) + offset) % NUM_MASTERS);
                end
            end
        end

        // A master takes the port only while no tile beat is in progress, and
        // ahead of a waiting tile request only on its turn.
        assign grant = state == IDLE && found && !pending && !line_open &&
            (master_turn || !(data_active || cache_bus.instruction_read || tile_upgrade));

        // Transaction phases; each master completion returns to IDLE. A
        // rejected drain beat sends SNOOP_WRITE_FAILED during its completion
        // cycle, and the master's beat completes with that error. SETTLE holds
        // the port for the cycle in which the tile handles the command.
        always_comb begin
            next_state = state;
            master_ready = '0;
            coherent.snoop_command = SNOOP_NONE;
            case (state)
                IDLE: begin
                    if (grant) begin
                        next_state = memory_map_pkg::is_cacheable(master_address[selected]) ? SNOOP : BEAT;
                    end
                end

                SNOOP: begin
                    coherent.snoop_command = master_write[owner] ? SNOOP_INVALIDATE : SNOOP_READ;
                    if (coherent.snoop_response == SNOOP_DIRTY) begin
                        next_state = DRAIN;
                    end
                    else if (coherent.snoop_response != SNOOP_PENDING) begin
                        next_state = BEAT;
                    end
                end

                DRAIN: begin
                    if (complete) begin
                        if (ramif.error) begin
                            coherent.snoop_command = SNOOP_WRITE_FAILED;
                            master_ready[owner] = 1'b1;
                            next_state = SETTLE;
                        end
                        else if (drain_beat == LAST_BEAT) begin
                            next_state = BEAT;
                        end
                    end
                end

                BEAT: begin
                    if (complete) begin
                        master_ready[owner] = 1'b1;
                        next_state = IDLE;
                    end
                end

                SETTLE: begin
                    next_state = IDLE;
                end

                default: begin
                    next_state = IDLE;
                end
            endcase
        end

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                state <= IDLE;
                owner <= '0;
                search_start <= '0;
                master_turn <= 1'b0;
                line_open <= 1'b0;
                lock_held <= 1'b0;
                drain_beat <= '0;
            end
            else begin
                state <= next_state;
                if (state == DRAIN && complete) begin
                    drain_beat <= ramif.error || drain_beat == LAST_BEAT ? '0 : drain_beat + 1'b1;
                end
                if (grant) begin
                    owner <= selected;
                    search_start <= selected == master_t'(NUM_MASTERS - 1) ? '0 : selected + 1'b1;
                end

                // A tile beat or upgrade completing while a master waits gives
                // the next grant to the master; the grant itself passes the
                // turn back.
                if (grant) begin
                    master_turn <= 1'b0;
                end
                else if (tile_port && (complete || tile_upgrade) && found) begin
                    master_turn <= 1'b1;
                end

                // Keep masters out until the final beat completes or a beat fails.
                if (tile_port && data_owner && complete) begin
                    line_open <= line_request && line_beat(cache_bus.data_address) != LAST_BEAT && !ramif.error;
                end

                // The lock takes effect once no master transaction runs on its line.
                lock_held <= coherent.lock && (lock_held || state == IDLE ||
                    coherent.lock_address[31:LINE_OFFSET_W] != owner_line);
            end
        end
    end
endmodule
