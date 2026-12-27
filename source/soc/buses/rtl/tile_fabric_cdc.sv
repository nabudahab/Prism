`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "coherence_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"

// Carries one tile's cache_fabric_if.vh channels, and with COHERENT its
// coherent_bus_if.vh sideband, from the tile clock domain (tile_clk,
// tile_n_rst) to the fabric domain (clk, n_rst). tile_bus and tile_coherent
// face the tile, which sees this bridge as its fabric; fabric_bus and
// fabric_coherent face the fabric, which sees the bridge as the tile.
//
// Each direction of each channel is one toggle plus a bundled payload, as in
// mmio_cdc.sv: the launch side holds the bundle until the receiver returns the
// toggle, and only the toggles pass through two-flop synchronizers.
//   I channel: one instruction beat at a time. The tile half captures the
//     address and completes the tile's beat when the fabric's {data, error}
//     returns. Instruction fetches never wait for data-channel messages.
//   D channel, tile to fabric: REQUEST (a beat or upgrade), NEXT_BEAT (a
//     subsequent write-back beat), LOCK {lock, lock_address, epoch} and ANSWER
//     {snoop_response, snoop_line, the tile's current request}. The fabric
//     half takes every message on arrival, so a snoop answer never waits
//     behind a request. The tile half also sends ANSWER once its tile has
//     handled SNOOP_WRITE_FAILED.
//   D channel, fabric to tile: BEAT {error, data, shared}, UPGRADE_GRANT
//     and SNOOP {command, address} share a queue of QUEUE_DEPTH entries.
//     They arrive in fabric order, so a line completes before a later snoop.
//     A pending LOCK_GRANT {epoch} takes the next free launch ahead of
//     queued messages.
//
// Fabric half (cache_fabric_if.vh, coherent_bus_if.vh as the requester):
// holds each beat stable until completion. It advances through the refill
// addresses without waiting for the tile. During COHERENT_WRITEBACK it
// holds data_write low after each nonfinal completion until NEXT_BEAT.
// The fabric must declare paced_line_beats. The bridge holds
// SNOOP_PENDING until ANSWER, then replaces its request with the answer's
// copy on that edge. SNOOP_WRITE_FAILED withdraws the request at once, and
// the next ANSWER presents the tile's current one. A lock
// that changes epoch while held falls for at least one clk before it rises.
// Tile half (the bus-side guarantees dcache.sv checks): no snoop between the
// beats of a line, at least one SNOOP_NONE tile_clk cycle after each
// completion or upgrade grant and between commands, and lock_wait =
// !(lock && grant epoch == lock epoch), so a dropped lock never inherits a
// stale grant.
//
// COHERENT=0 carries data beats only: the tile half answers the tile's
// coherence inputs as a system with no peer and fabric_coherent is unused.
// Assert n_rst and tile_n_rst together and release each on its own clock,
// fabric first; reset discards transport state. tile_in_reset is synchronous
// to clk and high while the tile half is held in reset: the fabric half then
// answers snoops SNOOP_MISS itself, because a tile in reset holds no line.
// Deassert it no later than the tile half's first message, or keep it low.
module tile_fabric_cdc #(
    parameter bit COHERENT = 1,
    parameter int QUEUE_DEPTH = coherence_pkg::LINE_BEATS + 2
) (
    input logic clk,
    input logic n_rst,
    input logic tile_in_reset,
    input logic tile_clk,
    input logic tile_n_rst,
    cache_fabric_if.fabric tile_bus,
    coherent_bus_if.bus tile_coherent,
    cache_fabric_if fabric_bus,
    coherent_bus_if.cache fabric_coherent
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    import coherence_pkg::*;

    // Epochs distinguish lock requests sent to the fabric. A pending grant
    // expires when the fabric drops its lock. An in-flight grant takes four
    // tile edges to consume, well before 16 more locks can cross.
    typedef logic [3:0] epoch_t;

    typedef enum logic [1:0] {
        TX_REQUEST,   // The tile's current request; enables and fields as presented.
        TX_NEXT_BEAT, // Subsequent write-back beat: write_data and mask.
        TX_LOCK,      // lock, lock_address and epoch as the tile now presents them.
        TX_ANSWER     // Snoop answer, line and the tile's request on the answer edge.
    } tx_kind_t;

    typedef struct packed {
        coherent_request_t request;
        logic read;
        logic write;
        word_t address;
        beat_t write_data;
        byte_mask_t mask;
    } request_t;

    typedef struct packed {
        tx_kind_t kind;
        request_t beat;
        logic lock;
        word_t lock_address;
        epoch_t epoch;
        snoop_response_t response;
        beat_t [LINE_BEATS-1:0] line;
    } tx_message_t;

    typedef enum logic [1:0] {
        RX_BEAT,          // Completion of the presented beat.
        RX_UPGRADE_GRANT, // Completion of the presented upgrade.
        RX_LOCK_GRANT,    // The lock of epoch is in effect.
        RX_SNOOP          // A lookup or SNOOP_WRITE_FAILED for address.
    } rx_kind_t;

    typedef struct packed {
        rx_kind_t kind;
        logic error;
        beat_t data;
        logic shared;
        epoch_t epoch;
        snoop_command_t command;
        word_t address;
    } rx_message_t;

    if (QUEUE_DEPTH < LINE_BEATS + 2) begin : queue_depth
        $error("tile_fabric_cdc needs %0d queue entries for line completions and two snoop messages", LINE_BEATS + 2);
    end

    // Toggle pairs. Only these cross through two-flop synchronizers; each
    // payload bundle is stable while its toggles differ.
    // scripts/vivado/tile_cdc.tcl false-paths each toggle into its first
    // stage and limits each payload path to the shorter clock period.
    logic fetch_request_toggle; // tile
    logic fetch_response_toggle; // fabric
    logic data_tx_toggle; // tile
    logic data_tx_ack_toggle; // fabric
    logic data_rx_toggle; // fabric
    logic data_rx_ack_toggle; // tile
    (* ASYNC_REG = "TRUE" *) logic fetch_request_meta, fetch_request_sync;
    (* ASYNC_REG = "TRUE" *) logic fetch_response_meta, fetch_response_sync;
    (* ASYNC_REG = "TRUE" *) logic data_tx_meta, data_tx_sync;
    (* ASYNC_REG = "TRUE" *) logic data_tx_ack_meta, data_tx_ack_sync;
    (* ASYNC_REG = "TRUE" *) logic data_rx_meta, data_rx_sync;
    (* ASYNC_REG = "TRUE" *) logic data_rx_ack_meta, data_rx_ack_sync;

    word_t fetch_request_payload; // tile launch bundle
    logic [BEAT_W:0] fetch_response_payload; // fabric launch bundle: {error, data}
    tx_message_t data_tx_payload; // tile launch bundle
    rx_message_t data_rx_payload; // fabric launch bundle

    // Tile half: instruction channel. IDLE captures one fetch; WAIT waits for
    // the returned toggle; REPLY completes the tile's beat on one tile_clk edge.
    typedef enum logic [1:0] {FETCH_IDLE, FETCH_WAIT, FETCH_REPLY} fetch_state_t;
    fetch_state_t fetch_state;
    logic [BEAT_W:0] fetch_response; // {error, data}; current only in REPLY

    assign tile_bus.instruction_wait = fetch_state != FETCH_REPLY;
    assign tile_bus.instruction_error = fetch_state == FETCH_REPLY && fetch_response[BEAT_W];
    assign tile_bus.instruction_data = fetch_response[BEAT_W-1:0];

    always_ff @(posedge tile_clk or negedge tile_n_rst) begin
        if (!tile_n_rst) begin
            fetch_response_meta <= 1'b0;
            fetch_response_sync <= 1'b0;
            fetch_request_toggle <= 1'b0;
            fetch_request_payload <= '0;
            fetch_response <= '0;
            fetch_state <= FETCH_IDLE;
        end
        else begin
            fetch_response_meta <= fetch_response_toggle;
            fetch_response_sync <= fetch_response_meta;
            case (fetch_state)
                // The tile holds instruction_read and its address through
                // the later REPLY edge (cache_fabric_if.vh).
                FETCH_IDLE: begin
                    if (tile_bus.instruction_read) begin
                        fetch_request_payload <= tile_bus.instruction_address;
                        fetch_request_toggle <= !fetch_request_toggle;
                        fetch_state <= FETCH_WAIT;
                    end
                end

                FETCH_WAIT: begin
                    if (fetch_response_sync == fetch_request_toggle) begin
                        fetch_response <= fetch_response_payload;
                        fetch_state <= FETCH_REPLY;
                    end
                end

                FETCH_REPLY: begin
                    fetch_state <= FETCH_IDLE;
                end

                default: begin
                    fetch_state <= FETCH_IDLE;
                end
            endcase
        end
    end

    // Fabric half: instruction channel. A new toggle presents the captured
    // address until the fabric completes it, then returns {error, data}.
    logic fetch_active;
    word_t fetch_address;
    assign fabric_bus.instruction_read = fetch_active;
    assign fabric_bus.instruction_address = fetch_address;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            fetch_request_meta <= 1'b0;
            fetch_request_sync <= 1'b0;
            fetch_response_toggle <= 1'b0;
            fetch_response_payload <= '0;
            fetch_active <= 1'b0;
            fetch_address <= '0;
        end
        else begin
            fetch_request_meta <= fetch_request_toggle;
            fetch_request_sync <= fetch_request_meta;
            if (!fetch_active && fetch_request_sync != fetch_response_toggle) begin
                fetch_address <= fetch_request_payload;
                fetch_active <= 1'b1;
            end
            else if (fetch_active && !fabric_bus.instruction_wait) begin
                fetch_response_payload <= {fabric_bus.instruction_error, fabric_bus.instruction_data};
                fetch_response_toggle <= fetch_request_sync;
                fetch_active <= 1'b0;
            end
        end
    end

    // Tile half: data channel.
    //   IDLE   the fabric half presents no beat of the tile's current request.
    //   WAIT   the fabric half holds the request; the next BEAT or
    //          UPGRADE_GRANT completes the tile's current beat.
    //   PACED  a write-back beat completed; send the next one as NEXT_BEAT.
    typedef enum logic [1:0] {DATA_IDLE, DATA_WAIT, DATA_PACED} data_state_t;
    typedef enum logic [1:0] {LINE_SINGLE, LINE_READ, LINE_WRITEBACK, LINE_UPGRADE} line_kind_t;
    data_state_t data_state;
    line_kind_t line_kind; // shape of the request the fabric half holds
    line_beat_t tile_beat_index; // Position of the next completion in the line.
    logic failure_handling; // the tile acts on SNOOP_WRITE_FAILED in this cycle
    logic resend; // the fabric half awaits the request that follows a write failure
    localparam line_beat_t LAST_BEAT = line_beat_t'(LINE_BEATS - 1);

    coherent_request_t tile_request;
    logic tile_beat; // the tile presents a data beat
    logic tile_active; // the tile presents a beat or an upgrade
    request_t tile_snapshot;
    line_kind_t tile_kind;

    logic rx_valid; // rx_head holds a message the tile half has not consumed
    rx_message_t rx_head;
    logic rx_consume;
    logic beat_ready; // rx_head completes the tile's current beat this cycle
    logic upgrade_ready;
    logic complete; // a beat or upgrade completes on this tile_clk edge
    logic line_open; // between the beats of one line
    logic tx_busy;
    logic tx_launch;
    tx_message_t tx_next;

    // Snoop presentation. quiet records a previous cycle with no command and
    // no completion, so a command follows each completion and each other
    // command by at least one SNOOP_NONE cycle.
    snoop_command_t snoop_command;
    word_t snoop_address; // held until the next command
    logic quiet;
    logic snoop_load;
    logic answer_ready; // the tile answers the presented lookup
    logic lookup_presented;

    // Lock epochs. lock_seen marks a lock already high on the previous edge,
    // when lock_epoch already names it.
    logic lock_seen;
    epoch_t lock_epoch;
    logic lock_live;
    logic sent_lock;
    epoch_t sent_epoch;
    logic lock_dirty; // the fabric half holds an older lock state
    logic grant_valid;
    epoch_t grant_epoch;

    assign tile_request = COHERENT ? tile_coherent.request : COHERENT_NONE;
    assign tile_beat = tile_bus.data_read || tile_bus.data_write;
    assign tile_active = tile_beat || tile_request == COHERENT_UPGRADE;
    assign tile_snapshot = '{request: tile_request, read: tile_bus.data_read, write: tile_bus.data_write,
        address: tile_bus.data_address, write_data: tile_bus.data_write_data, mask: tile_bus.data_mask};
    always_comb begin
        case (tile_request)
            COHERENT_READ, COHERENT_READ_EXCLUSIVE: begin
                tile_kind = LINE_READ;
            end

            COHERENT_WRITEBACK: begin
                tile_kind = LINE_WRITEBACK;
            end

            COHERENT_UPGRADE: begin
                tile_kind = LINE_UPGRADE;
            end

            default: begin
                tile_kind = LINE_SINGLE;
            end
        endcase
    end

    // A completion needs the matching presented beat or upgrade, so a cache
    // that leaves a gap between line beats completes nothing in the gap.
    assign beat_ready = rx_valid && rx_head.kind == RX_BEAT && data_state == DATA_WAIT &&
        snoop_command == SNOOP_NONE;
    assign upgrade_ready = rx_valid && rx_head.kind == RX_UPGRADE_GRANT && data_state == DATA_WAIT &&
        snoop_command == SNOOP_NONE;
    assign complete = (beat_ready && tile_beat) || (upgrade_ready && tile_request == COHERENT_UPGRADE);
    assign line_open = data_state == DATA_PACED || (data_state == DATA_WAIT && tile_beat_index != '0);

    assign tile_bus.data_wait = !beat_ready;
    assign tile_bus.data_error = beat_ready && rx_head.error;
    assign tile_bus.data_read_data = rx_head.data;

    assign lookup_presented = snoop_command == SNOOP_READ || snoop_command == SNOOP_INVALIDATE;
    assign answer_ready = lookup_presented && tile_coherent.snoop_response != SNOOP_PENDING;
    assign snoop_load = COHERENT && rx_valid && rx_head.kind == RX_SNOOP && snoop_command == SNOOP_NONE &&
        quiet && !line_open && !resend;
    assign lock_live = tile_coherent.lock && lock_seen;
    assign lock_dirty = lock_live != sent_lock || (lock_live && lock_epoch != sent_epoch);

    // A LOCK_GRANT is consumed on arrival; a SNOOP when it is presented.
    assign rx_consume = rx_valid && (complete || snoop_load || rx_head.kind == RX_LOCK_GRANT);

    if (COHERENT) begin : coherent_tile
        assign tile_coherent.shared = beat_ready && rx_head.shared;
        assign tile_coherent.upgrade_wait = !upgrade_ready;
        assign tile_coherent.lock_wait = !(lock_live && grant_valid && grant_epoch == lock_epoch);
        assign tile_coherent.snoop_command = snoop_command;
        assign tile_coherent.snoop_address = snoop_address;
    end
    else begin : private_tile
        assign tile_coherent.shared = 1'b0;
        assign tile_coherent.upgrade_wait = 1'b0;
        assign tile_coherent.lock_wait = 1'b0;
        assign tile_coherent.snoop_command = SNOOP_NONE;
        assign tile_coherent.snoop_address = '0;
    end

    // Launch priority: an answer first, so a lookup never waits behind the
    // tile's own traffic; then a lock change; then the paced write-back beat or a
    // new request. A request waits while a command is presented, because
    // the answer carries the tile's request on its edge.
    assign tx_busy = data_tx_toggle != data_tx_ack_sync;
    always_comb begin
        tx_next = '{kind: TX_REQUEST, beat: tile_snapshot, lock: lock_live,
            lock_address: tile_coherent.lock_address, epoch: lock_epoch,
            response: tile_coherent.snoop_response, line: tile_coherent.snoop_line};
        tx_launch = 1'b0;
        if (!tx_busy) begin
            if (COHERENT && (answer_ready || resend)) begin
                tx_next.kind = TX_ANSWER;
                tx_launch = 1'b1;
            end
            else if (COHERENT && lock_dirty) begin
                tx_next.kind = TX_LOCK;
                tx_launch = 1'b1;
            end
            else if (data_state == DATA_PACED && tile_bus.data_write) begin
                tx_next.kind = TX_NEXT_BEAT;
                tx_launch = 1'b1;
            end
            else if (data_state == DATA_IDLE && tile_active && snoop_command == SNOOP_NONE &&
                    !failure_handling) begin
                tx_launch = 1'b1;
            end
        end
    end

    always_ff @(posedge tile_clk or negedge tile_n_rst) begin
        if (!tile_n_rst) begin
            data_tx_ack_meta <= 1'b0;
            data_tx_ack_sync <= 1'b0;
            data_rx_meta <= 1'b0;
            data_rx_sync <= 1'b0;
            data_tx_toggle <= 1'b0;
            data_tx_payload <= '0;
            data_rx_ack_toggle <= 1'b0;
            rx_valid <= 1'b0;
            rx_head <= '0;
            data_state <= DATA_IDLE;
            line_kind <= LINE_SINGLE;
            tile_beat_index <= '0;
            snoop_command <= SNOOP_NONE;
            snoop_address <= '0;
            quiet <= 1'b0;
            failure_handling <= 1'b0;
            resend <= 1'b0;
            lock_seen <= 1'b0;
            lock_epoch <= '0;
            sent_lock <= 1'b0;
            sent_epoch <= '0;
            grant_valid <= 1'b0;
            grant_epoch <= '0;
        end
        else begin
            data_tx_ack_meta <= data_tx_ack_toggle;
            data_tx_ack_sync <= data_tx_ack_meta;
            data_rx_meta <= data_rx_toggle;
            data_rx_sync <= data_rx_meta;

            // A new toggle captures the stable fabric bundle; consuming it
            // returns the toggle, which releases the fabric's next message.
            if (rx_consume) begin
                rx_valid <= 1'b0;
                data_rx_ack_toggle <= !data_rx_ack_toggle;
            end
            else if (!rx_valid && data_rx_sync != data_rx_ack_toggle) begin
                rx_head <= data_rx_payload;
                rx_valid <= 1'b1;
            end

            if (tx_launch) begin
                data_tx_payload <= tx_next;
                data_tx_toggle <= !data_tx_toggle;
            end

            // Cancellations while TX is busy share the next unused epoch.
            // Counting every rise could wrap back to the lock still in flight.
            lock_seen <= tile_coherent.lock;
            if (tile_coherent.lock && !lock_seen) begin
                lock_epoch <= sent_epoch + 1'b1;
            end
            if (tx_launch && tx_next.kind == TX_LOCK) begin
                sent_lock <= lock_live;
                sent_epoch <= lock_epoch;
            end
            if (rx_valid && rx_head.kind == RX_LOCK_GRANT) begin
                grant_valid <= 1'b1;
                grant_epoch <= rx_head.epoch;
            end
            // A grant serves one lock, so it cannot match a later epoch that
            // wraps around to its value.
            else if (!lock_live) begin
                grant_valid <= 1'b0;
            end

            // A lookup stays presented until its answer launches; a write
            // failure lasts one cycle.
            quiet <= !complete && snoop_command == SNOOP_NONE && !snoop_load;
            if (snoop_load) begin
                snoop_command <= rx_head.command;
                snoop_address <= rx_head.address;
            end
            else if (snoop_command == SNOOP_WRITE_FAILED || (tx_launch && tx_next.kind == TX_ANSWER)) begin
                snoop_command <= SNOOP_NONE;
            end

            // The tile's request is final on the second edge after the
            // failure command; the answer then carries it.
            failure_handling <= snoop_command == SNOOP_WRITE_FAILED;
            if (failure_handling) begin
                resend <= 1'b1;
            end
            else if (tx_launch && tx_next.kind == TX_ANSWER) begin
                resend <= 1'b0;
            end

            // Request tracking. An answer replaces whatever the fabric half
            // held with the tile's current request.
            if (tx_launch && tx_next.kind == TX_ANSWER) begin
                data_state <= tile_active ? DATA_WAIT : DATA_IDLE;
                line_kind <= tile_kind;
                tile_beat_index <= '0;
            end
            else if (tx_launch && tx_next.kind == TX_REQUEST) begin
                data_state <= DATA_WAIT;
                line_kind <= COHERENT ? tile_kind : LINE_SINGLE;
                tile_beat_index <= '0;
            end
            else if (tx_launch && tx_next.kind == TX_NEXT_BEAT) begin
                data_state <= DATA_WAIT;
            end
            else if (complete) begin
                if (rx_head.kind == RX_BEAT && !rx_head.error && tile_beat_index != LAST_BEAT &&
                        line_kind inside {LINE_READ, LINE_WRITEBACK}) begin
                    tile_beat_index <= tile_beat_index + 1'b1;
                    if (line_kind == LINE_WRITEBACK) begin
                        data_state <= DATA_PACED;
                    end
                end
                else begin
                    tile_beat_index <= '0;
                    data_state <= DATA_IDLE;
                end
            end
        end
    end

    // Fabric half: data channel.
    //   IDLE    no request is presented.
    //   ACTIVE  request presented until its completion.
    //   PACED   a write-back holds request with data_write low until NEXT_BEAT.
    typedef enum logic [1:0] {FABRIC_IDLE, FABRIC_ACTIVE, FABRIC_PACED} fabric_state_t;
    fabric_state_t fabric_state;
    request_t presented; // fields of the request in ACTIVE and PACED
    logic beat_done; // the presented beat completes on this clk edge
    logic upgrade_done;
    logic line_continues; // A successful beat leaves at least one more.
    line_beat_t fabric_beat_index;
    logic fabric_line_open; // between the beats of the presented line
    logic message_active; // the arriving request or answer presents a beat or upgrade
    tx_message_t message;
    logic message_valid; // a tile message arrives on this clk edge

    logic lock;
    word_t lock_address;
    epoch_t epoch;
    logic relock; // a lock with a new epoch rises on the next edge
    word_t relock_address;
    epoch_t relock_epoch;
    logic granted; // the fabric has granted the current lock
    logic grant_pending;
    epoch_t pending_epoch;

    logic lookup_active; // a lookup has gone to the tile, or to the local MISS answer
    logic answered;
    snoop_response_t answer;
    beat_t [LINE_BEATS-1:0] answer_line; // held until the next answer
    snoop_command_t previous_command;
    logic lookup_command;
    logic tile_live; // the tile half has sent a message since tile_in_reset
    logic forward; // snoops go to the tile half
    logic write_failure; // SNOOP_WRITE_FAILED enters the queue on this edge
    logic resync; // requests launched before the tile saw a write failure are void

    rx_message_t queue[QUEUE_DEPTH];
    localparam int COUNT_W = $clog2(QUEUE_DEPTH + 1);
    logic [COUNT_W-1:0] queue_count;
    logic push;
    rx_message_t pushed;
    logic pop;
    logic rx_busy;
    logic rx_launch;

    assign message = data_tx_payload;
    assign message_valid = data_tx_sync != data_tx_ack_toggle;

    assign fabric_bus.data_read = fabric_state == FABRIC_ACTIVE && presented.read;
    assign fabric_bus.data_write = fabric_state == FABRIC_ACTIVE && presented.write;
    assign fabric_bus.data_address = presented.address;
    assign fabric_bus.data_write_data = presented.write_data;
    assign fabric_bus.data_mask = presented.mask;
    assign beat_done = (fabric_bus.data_read || fabric_bus.data_write) && !fabric_bus.data_wait;
    assign upgrade_done = COHERENT && fabric_state == FABRIC_ACTIVE && presented.request == COHERENT_UPGRADE &&
        !fabric_coherent.upgrade_wait;
    assign fabric_beat_index = line_beat(presented.address);
    assign line_continues = beat_done && !fabric_bus.data_error && fabric_beat_index != LAST_BEAT &&
        presented.request inside {COHERENT_READ, COHERENT_READ_EXCLUSIVE, COHERENT_WRITEBACK};

    assign fabric_line_open = fabric_state == FABRIC_PACED || (fabric_state == FABRIC_ACTIVE &&
        fabric_beat_index != '0 && presented.request inside {COHERENT_READ, COHERENT_READ_EXCLUSIVE, COHERENT_WRITEBACK});
    assign message_active = message.beat.read || message.beat.write ||
        (COHERENT && message.beat.request == COHERENT_UPGRADE);
    assign lookup_command = fabric_coherent.snoop_command == SNOOP_READ ||
        fabric_coherent.snoop_command == SNOOP_INVALIDATE;
    assign forward = !tile_in_reset || tile_live;
    assign write_failure = COHERENT && forward && fabric_coherent.snoop_command == SNOOP_WRITE_FAILED &&
        previous_command != SNOOP_WRITE_FAILED;

    if (COHERENT) begin : coherent_fabric
        assign fabric_coherent.request = fabric_state == FABRIC_IDLE ? COHERENT_NONE : presented.request;
        assign fabric_coherent.snoop_response = lookup_active && answered ? answer : SNOOP_PENDING;
        assign fabric_coherent.snoop_line = answer_line;
        assign fabric_coherent.lock = lock;
        assign fabric_coherent.lock_address = lock_address;
    end
    else begin : private_fabric
        assign fabric_coherent.request = COHERENT_NONE;
        assign fabric_coherent.snoop_response = SNOOP_MISS;
        assign fabric_coherent.snoop_line = '0;
        assign fabric_coherent.lock = 1'b0;
        assign fabric_coherent.lock_address = '0;
    end

    // At most one message enters the queue per edge: a completion goes to
    // the requester the fabric serves, a snoop only to its peers.
    always_comb begin
        push = 1'b0;
        pushed = '0;
        if (beat_done) begin
            push = 1'b1;
            pushed.kind = RX_BEAT;
            pushed.error = fabric_bus.data_error;
            pushed.data = fabric_bus.data_read_data;
            pushed.shared = COHERENT && fabric_coherent.shared;
        end
        else if (upgrade_done) begin
            push = 1'b1;
            pushed.kind = RX_UPGRADE_GRANT;
        end
        else if (write_failure || (COHERENT && forward && lookup_command && !lookup_active)) begin
            push = 1'b1;
            pushed.kind = RX_SNOOP;
            pushed.command = fabric_coherent.snoop_command;
            pushed.address = fabric_coherent.snoop_address;
        end
    end

    assign rx_busy = data_rx_toggle != data_rx_ack_sync;
    assign rx_launch = !rx_busy && (grant_pending || queue_count != 0);
    assign pop = rx_launch && !grant_pending;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            data_tx_meta <= 1'b0;
            data_tx_sync <= 1'b0;
            data_rx_ack_meta <= 1'b0;
            data_rx_ack_sync <= 1'b0;
            data_tx_ack_toggle <= 1'b0;
            data_rx_toggle <= 1'b0;
            data_rx_payload <= '0;
            fabric_state <= FABRIC_IDLE;
            presented <= '0;
            lock <= 1'b0;
            lock_address <= '0;
            epoch <= '0;
            relock <= 1'b0;
            relock_address <= '0;
            relock_epoch <= '0;
            granted <= 1'b0;
            grant_pending <= 1'b0;
            pending_epoch <= '0;
            lookup_active <= 1'b0;
            answered <= 1'b0;
            answer <= SNOOP_MISS;
            answer_line <= '0;
            previous_command <= SNOOP_NONE;
            resync <= 1'b0;
            tile_live <= 1'b0;
            queue_count <= '0;
            for (int entry = 0; entry < QUEUE_DEPTH; entry++) begin
                queue[entry] <= '0;
            end
        end
        else begin
            data_tx_meta <= data_tx_toggle;
            data_tx_sync <= data_tx_meta;
            data_rx_ack_meta <= data_rx_ack_toggle;
            data_rx_ack_sync <= data_rx_ack_meta;
            previous_command <= fabric_coherent.snoop_command;

            // Every tile message is taken on arrival and acknowledged at once.
            if (message_valid) begin
                data_tx_ack_toggle <= data_tx_sync;
            end
            if (message_valid) begin
                tile_live <= 1'b1;
            end
            else if (tile_in_reset) begin
                tile_live <= 1'b0;
            end

            // Request state. Completions advance it; REQUEST, NEXT_BEAT and
            // ANSWER replace it. The bus contracts keep the two apart: the
            // tile sends a request only after its completions, and a snoop
            // reaches this requester only between its transactions. A write
            // failure voids the request held here and any still on its way,
            // because the tile may withdraw them; ANSWER ends that.
            if (write_failure) begin
                presented <= '0;
                fabric_state <= FABRIC_IDLE;
                resync <= 1'b1;
            end
            else if (message_valid && message.kind == TX_ANSWER) begin
                presented <= message.beat;
                fabric_state <= message_active ? FABRIC_ACTIVE : FABRIC_IDLE;
                resync <= 1'b0;
            end
            else if (message_valid && message.kind == TX_REQUEST && !resync) begin
                presented <= message.beat;
                fabric_state <= message_active ? FABRIC_ACTIVE : FABRIC_IDLE;
            end
            else if (message_valid && message.kind == TX_NEXT_BEAT) begin
                presented.write <= 1'b1;
                presented.write_data <= message.beat.write_data;
                presented.mask <= message.beat.mask;
                fabric_state <= FABRIC_ACTIVE;
            end
            else if (line_continues) begin
                presented.address <= presented.address + word_t'(BEAT_BYTES);
                if (presented.request == COHERENT_WRITEBACK) begin
                    fabric_state <= FABRIC_PACED;
                end
            end
            else if (beat_done || upgrade_done) begin
                presented <= '0;
                fabric_state <= FABRIC_IDLE;
            end

            // Locks. A held lock with a new epoch falls for one cycle first,
            // so the fabric never carries an old grant into a new lock.
            if (COHERENT && message_valid && message.kind == TX_LOCK) begin
                if (message.lock && lock && message.epoch != epoch) begin
                    lock <= 1'b0;
                    relock <= 1'b1;
                    relock_address <= message.lock_address;
                    relock_epoch <= message.epoch;
                end
                else begin
                    lock <= message.lock;
                    relock <= 1'b0;
                    if (message.lock && !lock) begin
                        lock_address <= message.lock_address;
                        epoch <= message.epoch;
                    end
                end
            end
            else if (relock) begin
                lock <= 1'b1;
                lock_address <= relock_address;
                epoch <= relock_epoch;
                relock <= 1'b0;
            end

            if (!lock) begin
                granted <= 1'b0;
                grant_pending <= 1'b0;
            end
            else if (!granted && !fabric_coherent.lock_wait) begin
                granted <= 1'b1;
                grant_pending <= 1'b1;
                pending_epoch <= epoch;
            end
            if (rx_launch && grant_pending) begin
                grant_pending <= 1'b0;
            end

            // Snoops. A lookup waits for ANSWER, or answers SNOOP_MISS from
            // this register while the tile is in reset. The bus clears the
            // command once every peer has answered.
            if (!COHERENT || !lookup_command) begin
                lookup_active <= 1'b0;
                answered <= 1'b0;
            end
            else if (!lookup_active) begin
                lookup_active <= 1'b1;
                if (!forward) begin
                    answered <= 1'b1;
                    answer <= SNOOP_MISS;
                end
            end
            if (COHERENT && message_valid && message.kind == TX_ANSWER && !resync) begin
                answered <= lookup_active;
                answer <= message.response;
                answer_line <= message.line;
            end

            // The queue drains through the fabric-to-tile toggle; a lock
            // grant takes the next free launch.
            if (rx_launch) begin
                if (grant_pending) begin
                    data_rx_payload <= '{kind: RX_LOCK_GRANT, error: 1'b0, data: '0, shared: 1'b0,
                        epoch: pending_epoch, command: SNOOP_NONE, address: '0};
                end
                else begin
                    data_rx_payload <= queue[0];
                end
                data_rx_toggle <= !data_rx_toggle;
            end
            for (int entry = 0; entry < QUEUE_DEPTH; entry++) begin
                if (pop) begin
                    queue[entry] <= entry + 1 < QUEUE_DEPTH ? queue[entry + 1] : '0;
                end
                if (push && entry == int'(queue_count) - int'(pop)) begin
                    queue[entry] <= pushed;
                end
            end
            queue_count <= queue_count + COUNT_W'(push) - COUNT_W'(pop);
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk) begin
        if (n_rst) begin
            assert (!push || int'(queue_count) < QUEUE_DEPTH || pop)
            else begin
                $fatal(1, "tile_fabric_cdc fabric-to-tile queue overflow");
            end

            assert (!(message_valid && message.kind == TX_REQUEST) || fabric_state == FABRIC_IDLE)
            else begin
                $fatal(1, "tile_fabric_cdc received a request while one is presented");
            end

            assert (!(message_valid && message.kind == TX_NEXT_BEAT) ||
                (fabric_state == FABRIC_PACED && message.beat.address == presented.address))
            else begin
                $fatal(1, "tile_fabric_cdc received a continuation outside a write-back");
            end

            assert (!(message_valid && message.kind == TX_ANSWER) || !fabric_line_open)
            else begin
                $fatal(1, "tile_fabric_cdc received a snoop answer inside its own line");
            end

            assert (!(message_valid && (beat_done || upgrade_done) && message.kind != TX_LOCK))
            else begin
                $fatal(1, "tile_fabric_cdc request message coincides with a completion");
            end
        end
    end

    always @(posedge tile_clk) begin
        if (tile_n_rst) begin
            assert (!(rx_valid && rx_head.kind inside {RX_BEAT, RX_UPGRADE_GRANT}) || data_state == DATA_WAIT)
            else begin
                $fatal(1, "tile_fabric_cdc completion arrived with no request outstanding");
            end
        end
    end
`endif
endmodule
